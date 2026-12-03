package app.ferry.android

import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageInstaller
import android.net.Uri
import android.os.Bundle
import android.util.Log
import android.widget.Toast
import androidx.core.content.ContextCompat
import androidx.core.content.IntentCompat

/**
 * Installs a received APK. A single .apk opens the system installer (ACTION_VIEW); a folder of
 * base.apk + split APKs (as sent from the Apps tab) is installed through a PackageInstaller session.
 * Translucent, so it is a foreground activity while it starts the confirmation UI.
 */
class InstallActivity : Activity() {
    private var receiver: BroadcastReceiver? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val uris = IntentCompat.getParcelableArrayListExtra(intent, EXTRA_URIS, Uri::class.java).orEmpty()
        val split = intent.getBooleanExtra(EXTRA_SPLIT, false)
        if (uris.isEmpty()) { finish(); return }
        if (!split || uris.size == 1) {
            val view = Intent(Intent.ACTION_VIEW).setDataAndType(uris[0], APK_MIME)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            try { startActivity(view) } catch (e: Exception) {
                Toast.makeText(this, "No app can install APKs", Toast.LENGTH_LONG).show()
            }
            finish(); return
        }
        installSplits(uris)
    }

    private fun installSplits(uris: List<Uri>) {
        val action = "app.ferry.android.INSTALL_STATUS.${System.nanoTime()}"
        val r = object : BroadcastReceiver() {
            override fun onReceive(c: Context, i: Intent) {
                when (val status = i.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
                    PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                        val confirm = IntentCompat.getParcelableExtra(i, Intent.EXTRA_INTENT, Intent::class.java)
                        if (confirm != null) runCatching { startActivity(confirm.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
                    }
                    PackageInstaller.STATUS_SUCCESS -> { Toast.makeText(c, "Installed", Toast.LENGTH_SHORT).show(); finish() }
                    else -> {
                        val msg = i.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)
                        Log.w("FerryInstall", "install failed: $status $msg")
                        if (status != PackageInstaller.STATUS_FAILURE_ABORTED) {
                            Toast.makeText(c, "Couldn't install" + (msg?.let { ": $it" } ?: ""), Toast.LENGTH_LONG).show()
                        }
                        finish()
                    }
                }
            }
        }
        ContextCompat.registerReceiver(this, r, IntentFilter(action), ContextCompat.RECEIVER_NOT_EXPORTED)
        receiver = r
        Thread {
            try {
                val pi = packageManager.packageInstaller
                val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
                val sid = pi.createSession(params)
                pi.openSession(sid).use { session ->
                    uris.forEachIndexed { k, u ->
                        val size = contentResolver.openFileDescriptor(u, "r")?.use { it.statSize } ?: -1
                        contentResolver.openInputStream(u)!!.use { input ->
                            session.openWrite("apk$k.apk", 0, size).use { out ->
                                input.copyTo(out, 1 shl 20)
                                session.fsync(out)
                            }
                        }
                    }
                    val status = Intent(action).setPackage(packageName)
                    val pending = PendingIntent.getBroadcast(this, sid, status,
                        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE)
                    session.commit(pending.intentSender)
                }
            } catch (e: Exception) {
                Log.w("FerryInstall", "session failed", e)
                runOnUiThread { Toast.makeText(this, "Couldn't install: ${e.message}", Toast.LENGTH_LONG).show(); finish() }
            }
        }.start()
    }

    override fun onDestroy() {
        receiver?.let { runCatching { unregisterReceiver(it) } }
        super.onDestroy()
    }

    companion object {
        private const val EXTRA_URIS = "uris"
        private const val EXTRA_SPLIT = "split"

        fun intent(ctx: Context, t: InstallTarget) = Intent(ctx, InstallActivity::class.java)
            .putParcelableArrayListExtra(EXTRA_URIS, ArrayList(t.uris))
            .putExtra(EXTRA_SPLIT, t.split)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            .setData(Uri.parse("ferry://install/${System.nanoTime()}"))
    }
}
