package app.ferry.android

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.media.AudioAttributes
import android.net.Uri
import android.os.Build
import android.util.Size
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat

object Notifs {
    const val CH_READY = "ready"
    /** Channel sounds can't change after creation: the version suffix makes the new sounds apply on upgrade. */
    const val CH_INCOMING = "incoming_v2"
    const val CH_PROGRESS = "progress"
    const val CH_COMPLETED = "completed_v2"
    const val CH_SENT = "sent_v2"
    private val OLD_CHANNELS = listOf("offers", "done")

    const val ID_SERVICE = 1
    fun offerNotifId(key: Int) = 10_000 + key
    fun transferNotifId(id: Int) = 20_000 + id

    private val VIBRATION = longArrayOf(0, 180, 120, 180)

    private fun rawUri(ctx: Context, res: Int) =
        Uri.parse("${ContentResolver.SCHEME_ANDROID_RESOURCE}://${ctx.packageName}/$res")

    fun createChannels(ctx: Context) {
        val nm = ctx.getSystemService(NotificationManager::class.java)
        OLD_CHANNELS.forEach { runCatching { nm.deleteNotificationChannel(it) } }
        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_NOTIFICATION_EVENT)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()
        nm.createNotificationChannels(listOf(
            NotificationChannel(CH_READY, "Ready to receive", NotificationManager.IMPORTANCE_MIN).apply {
                description = "Shown while Ferry is visible to nearby devices or transferring"
                setShowBadge(false)
            },
            NotificationChannel(CH_INCOMING, "Incoming files", NotificationManager.IMPORTANCE_HIGH).apply {
                description = "Pops up when a nearby device wants to send you something"
                setSound(rawUri(ctx, R.raw.ferry_incoming), attrs)
                enableVibration(true)
                vibrationPattern = VIBRATION
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            },
            NotificationChannel(CH_PROGRESS, "Transfer progress", NotificationManager.IMPORTANCE_LOW).apply {
                setShowBadge(false)
            },
            NotificationChannel(CH_COMPLETED, "Completed", NotificationManager.IMPORTANCE_DEFAULT).apply {
                description = "Files or text received"
                setSound(rawUri(ctx, R.raw.ferry_done), attrs)
            },
            NotificationChannel(CH_SENT, "Sent", NotificationManager.IMPORTANCE_LOW).apply {
                description = "Your files were delivered"
                setShowBadge(false)
            },
        ))
    }

    fun canPost(ctx: Context) =
        Build.VERSION.SDK_INT < 33 ||
            ContextCompat.checkSelfPermission(ctx, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED

    /**
     * Android 14+: full-screen intents need a user grant for non-calling apps.
     * The Play build has no USE_FULL_SCREEN_INTENT permission at all (Play allows it only for calling and
     * alarm apps), so it never uses a full-screen intent and never asks for one.
     */
    fun canFullScreen(ctx: Context): Boolean =
        !BuildConfig.PLAY_BUILD &&
            (Build.VERSION.SDK_INT < 34 || ctx.getSystemService(NotificationManager::class.java).canUseFullScreenIntent())

    /** Whether to show the "Allow full-screen alerts" prompts (Setup guide, Settings). Never in the Play build. */
    fun fullScreenPromptNeeded(ctx: Context): Boolean = !BuildConfig.PLAY_BUILD && !canFullScreen(ctx)

    @android.annotation.SuppressLint("MissingPermission")
    private fun post(ctx: Context, id: Int, n: Notification) {
        if (!canPost(ctx)) return
        runCatching { NotificationManagerCompat.from(ctx).notify(id, n) }
    }

    fun cancel(ctx: Context, id: Int) = NotificationManagerCompat.from(ctx).cancel(id)

    private fun flags() = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE

    private fun mainIntent(ctx: Context) = PendingIntent.getActivity(
        ctx, 0, Intent(ctx, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_NEW_TASK), flags()
    )

    private fun action(ctx: Context, action: String, req: Int, extras: Intent.() -> Unit = {}) =
        PendingIntent.getBroadcast(
            ctx, req, Intent(ctx, ActionReceiver::class.java).setAction(action).apply(extras), flags()
        )

    fun serviceNotification(ctx: Context, receiving: Boolean = true): Notification {
        val ip = Net.localIpv4()
        val b = NotificationCompat.Builder(ctx, CH_READY)
            .setSmallIcon(R.drawable.ic_stat_ferry)
            .setOngoing(true)
            .setShowWhen(false)
            .setPriority(NotificationCompat.PRIORITY_MIN)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setContentIntent(mainIntent(ctx))
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
        if (!receiving) {
            return b.setContentTitle("Ferry is transferring files")
                .setContentText("Keeps running if you leave the app")
                .build()
        }
        return b.setContentTitle("Ferry is ready to receive")
            .setContentText("Visible as ${Prefs.name.value}" + (ip?.let { " · $it" } ?: ""))
            .addAction(0, "Turn off", action(ctx, ActionReceiver.STOP_RECEIVING, 1))
            .build()
    }

    /** Heads-up (or full-screen when locked) offer with Accept / Decline. Silent if the app shows its own popup. */
    fun offer(ctx: Context, p: Offers.Pending, inApp: Boolean) {
        val o = p.offer
        val title = "${o.senderName} wants to share"
        val body = Offers.describe(o)
        val details = if (o.text != null) o.text.take(500) else
            o.files.take(6).joinToString("\n") { it.name } + if (o.files.size > 6) "\n+${o.files.size - 6} more" else ""
        val full = PendingIntent.getActivity(ctx, 50_000 + p.key, IncomingActivity.intent(ctx, p.key), flags())
        val b = NotificationCompat.Builder(ctx, CH_INCOMING)
            .setSmallIcon(R.drawable.ic_stat_ferry)
            .setContentTitle(title)
            .setContentText(body)
            .setSubText(NetLogic.platformLabel(o.platform)) // "Ferry • Windows"
            .setStyle(NotificationCompat.BigTextStyle().bigText("$body\n$details"))
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setOngoing(true)
            .setAutoCancel(false)
            .setTimeoutAfter(Proto.DECISION_TIMEOUT_MS)
            .setContentIntent(full)
            .setVibrate(VIBRATION)
            // Own group: otherwise Android 15+ auto-groups it with our other notifications and silences it.
            .setGroup("ferry.offer.${p.key}")
            .addAction(0, "Decline", action(ctx, ActionReceiver.DECLINE, 100_000 + p.key) { putExtra("key", p.key) })
            .addAction(0, "Accept", action(ctx, ActionReceiver.ACCEPT, 200_000 + p.key) { putExtra("key", p.key) })
            .addAction(0, "Always accept", action(ctx, ActionReceiver.ALWAYS, 300_000 + p.key) { putExtra("key", p.key) })
        val fsi = !BuildConfig.PLAY_BUILD && !inApp && canFullScreen(ctx)
        if (fsi) b.setFullScreenIntent(full, true)
        if (inApp || !Prefs.sounds.value) b.setSilent(true)
        android.util.Log.i("FerryNotifs", "offer ${p.key}: inApp=$inApp fullScreen=$fsi sounds=${Prefs.sounds.value}")
        post(ctx, offerNotifId(p.key), b.build())
    }

    fun transferProgress(ctx: Context, t: Transfer) {
        val verb = if (t.dir == Dir.IN) "Receiving from" else "Sending to"
        val text = when (t.state) {
            TState.CONNECTING -> "Connecting…"
            TState.WAITING -> "Waiting for ${t.peerName} to accept…"
            TState.RECONNECTING -> "Reconnecting… · ${Fmt.bytes(t.done)} of ${Fmt.bytes(t.total)}"
            else -> (t.note?.let { "$it " } ?: "") + "${Fmt.bytes(t.done)} of ${Fmt.bytes(t.total)} · ${Fmt.speed(t.speed)}"
        }
        val n = NotificationCompat.Builder(ctx, CH_PROGRESS)
            .setSmallIcon(if (t.dir == Dir.IN) android.R.drawable.stat_sys_download else android.R.drawable.stat_sys_upload)
            .setContentTitle("$verb ${t.peerName}…")
            .setSubText(t.title)
            .setContentText(text)
            .setProgress(1000, (t.fraction * 1000).toInt(), t.state != TState.ACTIVE)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setContentIntent(mainIntent(ctx))
            .addAction(0, "Cancel", action(ctx, ActionReceiver.CANCEL, 400_000 + t.id) { putExtra("id", t.id) })
            .build()
        post(ctx, transferNotifId(t.id), n)
    }

    private fun thumbnail(ctx: Context, t: Transfer): Bitmap? {
        val uri = t.uris.firstOrNull() ?: return null
        val mime = t.mimes.firstOrNull() ?: return null
        if (!mime.startsWith("image/") && !mime.startsWith("video/")) return null
        return runCatching { ctx.contentResolver.loadThumbnail(uri, Size(640, 640), null) }.getOrNull()
    }

    fun transferFinished(ctx: Context, t: Transfer) {
        val nid = transferNotifId(t.id)
        if (t.state == TState.CANCELLED) { cancel(ctx, nid); return }
        val inApp = AppState.foreground
        val channel = when {
            t.dir == Dir.IN && t.state == TState.DONE -> CH_COMPLETED
            t.dir == Dir.OUT && t.state == TState.DONE -> CH_SENT
            else -> CH_PROGRESS.takeIf { t.state == TState.PAUSED } ?: CH_COMPLETED
        }
        val b = NotificationCompat.Builder(ctx, channel)
            .setSmallIcon(R.drawable.ic_stat_ferry)
            .setAutoCancel(true)
            .setGroup("ferry.transfer.${t.id}") // not auto-grouped (and silenced) with our other notifications
            .setContentIntent(mainIntent(ctx))
        if (inApp || !Prefs.sounds.value) b.setSilent(true)
        when {
            t.dir == Dir.IN && t.state == TState.DONE && t.text != null -> {
                val url = Offers.singleUrl(t.text)
                b.setContentTitle(if (url != null) "Link from ${t.peerName}" else "Text from ${t.peerName} · copied")
                    .setContentText(t.text)
                    .setStyle(NotificationCompat.BigTextStyle().bigText(t.text))
                    .addAction(0, "Copy", action(ctx, ActionReceiver.COPY, 500_000 + t.id) { putExtra("text", t.text) })
                if (url != null) {
                    val open = PendingIntent.getActivity(ctx, 600_000 + t.id, OpenActivity.urlIntent(ctx, url), flags())
                    b.setContentIntent(open).addAction(0, "Open", open)
                }
            }
            t.dir == Dir.IN && t.state == TState.DONE -> {
                val open = PendingIntent.getActivity(ctx, 700_000 + t.id, OpenActivity.filesIntent(ctx, t.uris, t.mimes), flags())
                val folder = PendingIntent.getActivity(ctx, 750_000 + t.id, OpenActivity.filesIntent(ctx, emptyList(), emptyList()), flags())
                b.setContentTitle("Received ${Fmt.count(t.fileCount, "file")} from ${t.peerName}")
                    .setContentText("${t.title} · ${Fmt.bytes(t.total)} · saved to Download/Ferry")
                    .setContentIntent(open)
                if (t.fileCount == 1) b.addAction(0, "Open", open)
                b.addAction(0, "Show folder", folder)
                t.installable?.let { target ->
                    val install = PendingIntent.getActivity(ctx, 800_000 + t.id, InstallActivity.intent(ctx, target), flags())
                    b.addAction(0, "Install", install)
                }
                thumbnail(ctx, t)?.let { bmp ->
                    b.setLargeIcon(bmp).setStyle(NotificationCompat.BigPictureStyle().bigPicture(bmp).bigLargeIcon(null as Bitmap?))
                }
            }
            t.dir == Dir.OUT && t.state == TState.DONE -> {
                b.setContentTitle("Sent to ${t.peerName}")
                    .setContentText(if (t.text != null) "Text delivered" else "${t.title} · ${Fmt.bytes(t.total)} · ${Fmt.speed(t.avgSpeed)}")
                    .setTimeoutAfter(15_000)
                    .setPriority(NotificationCompat.PRIORITY_LOW)
            }
            t.state == TState.PAUSED -> {
                b.setContentTitle(if (t.dir == Dir.IN) "Paused: from ${t.peerName}" else "Paused: sending to ${t.peerName}")
                    .setContentText("${t.title} · ${Fmt.bytes(t.done)} of ${Fmt.bytes(t.total)}" + (t.message?.let { " · $it" } ?: ""))
                    .setPriority(NotificationCompat.PRIORITY_LOW)
                    .setSilent(true)
                if (t.dir == Dir.OUT) {
                    val resume = PendingIntent.getActivity(ctx, 900_000 + t.id,
                        Intent(ctx, MainActivity::class.java).setAction(MainActivity.ACTION_RESUME).putExtra("id", t.id)
                            .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_NEW_TASK), flags())
                    b.addAction(0, "Resume", resume).setContentIntent(resume)
                }
            }
            t.state == TState.DECLINED -> {
                b.setContentTitle("${t.peerName} declined").setContentText(t.title)
                    .setTimeoutAfter(30_000).setSilent(true)
            }
            else -> {
                b.setContentTitle(if (t.dir == Dir.IN) "Couldn't receive from ${t.peerName}" else "Couldn't send to ${t.peerName}")
                    .setContentText(t.message ?: "Transfer failed")
                    .setSilent(true)
            }
        }
        cancel(ctx, nid)
        post(ctx, nid, b.build())
        // sounds/haptics we play ourselves (in-app, or channel-less events)
        if (t.state == TState.DONE) {
            if (t.dir == Dir.IN && inApp) { Sounds.done(); AppEvents.received(t) }
            if (t.dir == Dir.OUT) Sounds.sent()
        }
    }
}
