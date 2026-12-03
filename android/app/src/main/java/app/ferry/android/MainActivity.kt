package app.ferry.android

import android.Manifest
import android.annotation.SuppressLint
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.OpenableColumns
import android.provider.Settings
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Android
import androidx.compose.material.icons.rounded.Description
import androidx.compose.material.icons.rounded.Link
import androidx.compose.material.icons.rounded.Notes
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshots.SnapshotStateMap
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.lifecycleScope
import app.ferry.android.ui.AddDeviceDialog
import app.ferry.android.ui.ChooserActions
import app.ferry.android.ui.ChooserState
import app.ferry.android.ui.DeviceChooserSheet
import app.ferry.android.ui.FerryTheme
import app.ferry.android.ui.GuideActions
import app.ferry.android.ui.GuideScreen
import app.ferry.android.ui.GuideState
import app.ferry.android.ui.HomeActions
import app.ferry.android.ui.HomeScreen
import app.ferry.android.ui.HomeState
import app.ferry.android.ui.OfferDialog
import app.ferry.android.ui.PickedFile
import app.ferry.android.ui.SendScreen
import app.ferry.android.ui.SendScreenActions
import app.ferry.android.ui.SendSelection
import app.ferry.android.ui.SettingsExtras
import app.ferry.android.ui.SettingsScreen
import app.ferry.android.ui.SettingsState
import app.ferry.android.ui.ShareFerryScreen
import app.ferry.android.ui.TransferActions
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

/** What the device chooser will send. */
sealed class Payload {
    class Sources(val sources: List<SendSource>, val title: String, val summary: String, val apps: Boolean = false) : Payload()
    class Text(val text: String) : Payload()
}

class MainActivity : ComponentActivity() {
    private var target: Peer? = null
    private var resumeTick by mutableIntStateOf(0)
    private var screen by mutableStateOf("home")
    private val selection = SendSelection()
    private var payload by mutableStateOf<Payload?>(null)
    private val chooserSelected = mutableStateMapOf<String, Boolean>()
    private val chooserSent: SnapshotStateMap<String, Int> = mutableStateMapOf()

    /** Device tile tap: pick files, send straight to that device. */
    private val picker = registerForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        val p = target ?: return@registerForActivityResult
        if (uris.isNotEmpty()) {
            Sender.persistAccess(this, uris)
            Sender.sendUris(this, p, uris)
        }
    }
    /** Send picker → Files tab. */
    private val filesPicker = registerForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        Sender.persistAccess(this, uris) // so Resume works after a restart
        addPicked(uris, media = false)
    }
    /** Send picker → Photos & Videos tab (system Photo Picker). */
    private val mediaPicker = registerForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(100)) { uris ->
        Sender.persistAccess(this, uris)
        addPicked(uris, media = true)
    }
    private val notifPermission = registerForActivityResult(ActivityResultContracts.RequestPermission()) {
        resumeTick++
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        savedInstanceState?.getStringArray("target")?.let { a ->
            target = Peer(a[0], a[1], a[2], a[3], a[4].toInt(), a[5] == "1")
        }
        savedInstanceState?.getString("screen")?.let { screen = it }
        if (!Prefs.onboarded && savedInstanceState == null) screen = "guide"
        if (Prefs.firstLaunch) Prefs.markLaunched()
        FerryService.sync(this)
        handleIntent(intent)

        setContent {
            FerryTheme {
                val name by Prefs.name.collectAsStateWithLifecycle()
                val receiving by Prefs.receiving.collectAsStateWithLifecycle()
                val peers by Discovery.peers.collectAsStateWithLifecycle()
                val scanning by Discovery.scanning.collectAsStateWithLifecycle()
                val addrs by Discovery.localAddrs.collectAsStateWithLifecycle()
                val net by Discovery.netStatus.collectAsStateWithLifecycle()
                val transfers by Transfers.list.collectAsStateWithLifecycle()
                val trusted by Prefs.trusted.collectAsStateWithLifecycle()
                val offers by Offers.pending.collectAsStateWithLifecycle()
                val sounds by Prefs.sounds.collectAsStateWithLifecycle()
                val vibrate by Prefs.vibrate.collectAsStateWithLifecycle()
                var slowWifi by remember { mutableStateOf(false) }
                var received by remember { mutableStateOf<Transfer?>(null) }
                var showAdd by remember { mutableStateOf(false) }
                LaunchedEffect(Unit) {
                    while (true) {
                        slowWifi = withContext(Dispatchers.IO) {
                            val f = Net.wifiFrequency(this@MainActivity)
                            f != null && f < 4900 && !Net.isHotspot()
                        }
                        delay(5000)
                    }
                }
                LaunchedEffect(Unit) {
                    AppEvents.received.collect { t ->
                        if (t.text == null) { received = t; launch { delay(10_000); if (received?.id == t.id) received = null } }
                    }
                }

                when (screen) {
                    "settings" -> {
                        val tick = resumeTick
                        SettingsScreen(
                            SettingsState(
                                name, trusted, batteryUnrestricted().also { tick }, notificationsAllowed(),
                                addrs.joinToString { "${it.label} ${it.ip}" }.ifEmpty { null }, Receiver.port, Prefs.deviceId,
                                sounds, vibrate, !Notifs.fullScreenPromptNeeded(this),
                            ),
                            onBack = { screen = "home" },
                            onRename = { Prefs.setName(it) },
                            onUntrust = { Prefs.untrust(it) },
                            onBattery = { requestBattery() },
                            onNotifications = { openNotificationSettings() },
                            onOpenFolder = { OpenActivity.openFolder(this) },
                            extras = SettingsExtras(
                                setSounds = { Prefs.setSounds(it) },
                                setVibrate = { Prefs.setVibrate(it) },
                                notificationSettings = { appNotificationSettings() },
                                fullScreenSettings = { fullScreenSettings() },
                                openGuide = { screen = "guide" },
                                shareFerry = { screen = "shareFerry" },
                            ),
                        )
                    }
                    "send" -> SendScreen(selection, SendScreenActions(
                        back = { screen = "home" },
                        pickFiles = { runCatching { filesPicker.launch(arrayOf("*/*")) } },
                        pickMedia = {
                            runCatching { mediaPicker.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo)) }
                        },
                        next = { openChooserForSelection() },
                    ))
                    "shareFerry" -> ShareFerryScreen(
                        BuildConfig.VERSION_NAME,
                        onBack = { screen = "home" },
                        onSendNearby = {
                            val src = Apps.selfSource(this)
                            openChooser(Payload.Sources(listOf(src), "Send Ferry", src.name, apps = true))
                        },
                        onShareApk = { shareOwnApk() },
                    )
                    "guide" -> {
                        val tick = resumeTick
                        GuideScreen(
                            GuideState(name, notificationsAllowed().also { tick }, !Notifs.fullScreenPromptNeeded(this), batteryUnrestricted(),
                                addrs.joinToString(" · ") { "${it.label} ${it.ip}" }),
                            GuideActions(
                                rename = { Prefs.setName(it) },
                                requestNotifications = {
                                    if (Build.VERSION.SDK_INT >= 33) notifPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
                                },
                                fullScreenSettings = { fullScreenSettings() },
                                battery = { requestBattery() },
                                finish = { Prefs.markOnboarded(); screen = "home" },
                            ),
                        )
                    }
                    else -> HomeScreen(
                        HomeState(name, addrs, receiving, peers, transfers, scanning, slowWifi, received, net),
                        HomeActions(
                            setReceiving = { on -> Prefs.setReceiving(on); FerryService.sync(this) },
                            pickFiles = { p -> target = p; runCatching { picker.launch(arrayOf("*/*")) } },
                            sendText = { p, t -> Sender.sendText(this, p, t) },
                            openSend = { screen = "send" },
                            refresh = { Discovery.refresh() },
                            addDevice = { hp -> Prefs.addManual(hp) },
                            removeManual = { p -> Prefs.removeManual(p.id.removePrefix("manual:")) },
                            openSettings = { screen = "settings" },
                            openGuide = { screen = "guide" },
                            openShareFerry = { screen = "shareFerry" },
                            dismissReceived = { received = null },
                            transfer = { t -> transferActions(t) },
                            canResume = { t -> t.dir == Dir.OUT && Sender.canResume(t.id) },
                            clearFinished = { Transfers.clearFinished() },
                        ),
                    )
                }

                payload?.let { pl ->
                    val outgoing = chooserSent.mapNotNull { (pid, tid) -> transfers.firstOrNull { it.id == tid }?.let { pid to it } }.toMap()
                    DeviceChooserSheet(
                        ChooserState(
                            title = when (pl) { is Payload.Sources -> pl.title; is Payload.Text -> "Send text" },
                            summary = when (pl) { is Payload.Sources -> pl.summary; is Payload.Text -> pl.text.take(120) },
                            icon = when (pl) {
                                is Payload.Sources -> if (pl.apps) Icons.Rounded.Android else Icons.Rounded.Description
                                is Payload.Text -> if (Offers.singleUrl(pl.text) != null) Icons.Rounded.Link else Icons.Rounded.Notes
                            },
                            peers = peers, scanning = scanning, outgoing = outgoing,
                            selected = chooserSelected.filterValues { it }.keys,
                            net = net,
                        ),
                        ChooserActions(
                            toggle = { p -> chooserSelected[p.id] = chooserSelected[p.id] != true },
                            refresh = { Discovery.refresh() },
                            addByIp = { showAdd = true },
                            send = {
                                val chosen = peers.filter { chooserSelected[it.id] == true }
                                for (p in chosen) {
                                    val existing = chooserSent[p.id]?.let { id -> transfers.firstOrNull { it.id == id } }
                                    if (existing != null && !existing.finished) continue
                                    chooserSent[p.id] = when (pl) {
                                        is Payload.Sources -> Sender.send(this, p, pl.sources)
                                        is Payload.Text -> Sender.sendText(this, p, pl.text)
                                    }
                                }
                                chooserSelected.clear()
                                if (screen == "send") { selection.clear(); screen = "home" }
                            },
                            close = { payload = null },
                            cancelAll = { chooserSent.values.forEach { Transfers.cancel(it) } },
                        ),
                    )
                }
                if (showAdd) AddDeviceDialog(onDismiss = { showAdd = false }, onAdd = { showAdd = false; Prefs.addManual(it) })
                offers.firstOrNull()?.let { OfferDialog(it) }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleIntent(intent)
    }

    private fun handleIntent(i: Intent?) {
        if (i?.action == ACTION_RESUME) {
            val id = i.getIntExtra("id", -1)
            if (id > 0) { FerryService.sync(this); Sender.resume(this, id) }
        }
    }

    private fun transferActions(t: Transfer) = TransferActions(
        cancel = { Transfers.cancel(t.id) },
        dismiss = { Transfers.dismiss(t.id) },
        open = {
            when {
                t.text != null -> Offers.singleUrl(t.text)?.let { startActivity(OpenActivity.urlIntent(this, it)) }
                t.uris.size == 1 -> OpenActivity.openFile(this, t.uris[0], t.mimes.firstOrNull())
                else -> OpenActivity.openFolder(this)
            }
        },
        copy = {
            t.text?.let { Receiver.copyText(this, it) }
            Toast.makeText(this, "Copied", Toast.LENGTH_SHORT).show()
        },
        resume = { FerryService.sync(this); Sender.resume(this, t.id) },
        install = { t.installable?.let { startActivity(InstallActivity.intent(this, it)) } },
        showFolder = { OpenActivity.openFolder(this) },
    )

    private fun openChooser(p: Payload) {
        chooserSelected.clear()
        chooserSent.clear()
        // preselect when there's exactly one device
        Discovery.peers.value.singleOrNull()?.let { chooserSelected[it.id] = true }
        payload = p
        Discovery.refresh()
    }

    private fun openChooserForSelection() {
        if (selection.isText) {
            if (selection.text.isNotBlank()) openChooser(Payload.Text(selection.text))
            return
        }
        val sources = selection.files.map { SendSource.Content(it.uri) } + selection.apps.values.flatMap { Apps.sources(it) }
        if (sources.isEmpty()) return
        val names = selection.files.map { it.name } + selection.apps.values.map { it.label }
        val summary = (if (names.size == 1) names[0] else "${names[0]} and ${names.size - 1} more") + " · " + Fmt.bytes(selection.bytes)
        openChooser(Payload.Sources(sources, "Send ${Fmt.count(selection.count, "item")}", summary, apps = selection.files.isEmpty()))
    }

    private fun addPicked(uris: List<Uri>, media: Boolean) {
        if (uris.isEmpty()) return
        lifecycleScope.launch {
            val picked = withContext(Dispatchers.IO) {
                uris.filter { u -> selection.files.none { it.uri == u } }.map { u ->
                    var n: String? = null; var size: Long? = null
                    runCatching {
                        contentResolver.query(u, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
                            if (c.moveToFirst()) {
                                if (!c.isNull(0)) n = c.getString(0)
                                if (!c.isNull(1)) size = c.getLong(1)
                            }
                        }
                    }
                    PickedFile(u, n ?: u.lastPathSegment ?: "file", size, media)
                }
            }
            selection.files.addAll(picked)
        }
    }

    /** "Share Ferry APK…" via the system share sheet (cache copy + FileProvider). */
    private fun shareOwnApk() {
        lifecycleScope.launch {
            val f = withContext(Dispatchers.IO) {
                runCatching {
                    val src = Apps.selfSource(this@MainActivity)
                    val dir = File(cacheDir, "share").apply { mkdirs() }
                    dir.listFiles()?.forEach { it.delete() }
                    File(dir, src.name).also { out -> File(src.path).inputStream().use { i -> out.outputStream().use { i.copyTo(it, 1 shl 20) } } }
                }.getOrNull()
            } ?: return@launch
            val uri = FileProvider.getUriForFile(this@MainActivity, "$packageName.files", f)
            val send = Intent(Intent.ACTION_SEND).setType(APK_MIME).putExtra(Intent.EXTRA_STREAM, uri)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            send.clipData = android.content.ClipData.newRawUri(f.name, uri)
            val chooser = Intent.createChooser(send, "Share Ferry APK")
                .putExtra(Intent.EXTRA_EXCLUDE_COMPONENTS, arrayOf(android.content.ComponentName(this@MainActivity, ShareActivity::class.java)))
            runCatching { startActivity(chooser) }
        }
    }

    override fun onStart() {
        super.onStart()
        Discovery.acquire("main")
    }

    override fun onResume() {
        super.onResume()
        resumeTick++
    }

    override fun onStop() {
        Discovery.release("main")
        super.onStop()
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putString("screen", screen)
        target?.let { outState.putStringArray("target", arrayOf(it.id, it.name, it.platform, it.host, it.port.toString(), if (it.manual) "1" else "0")) }
    }

    private fun notificationsAllowed() = Build.VERSION.SDK_INT < 33 ||
        ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED

    private fun batteryUnrestricted() = getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(packageName)

    /**
     * full: the system "Allow Ferry to run in background?" dialog (REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).
     * play: Play restricts that permission, so open Ferry's App info page (Battery → Unrestricted) instead,
     * falling back to the system battery optimization list.
     */
    @SuppressLint("BatteryLife")
    private fun requestBattery() {
        val details = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName"))
        val list = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
        val tries = if (BuildConfig.PLAY_BUILD) listOf(details, list) else listOf(
            Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:$packageName")),
            details, list,
        )
        for (i in tries) if (runCatching { startActivity(i) }.isSuccess) return
    }

    private fun appNotificationSettings() {
        runCatching {
            startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName))
        }
    }

    private fun fullScreenSettings() {
        if (BuildConfig.PLAY_BUILD) return // never offered in the Play build (no USE_FULL_SCREEN_INTENT)
        if (Build.VERSION.SDK_INT >= 34) {
            val ok = runCatching {
                startActivity(Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT, Uri.parse("package:$packageName")))
            }.isSuccess
            if (ok) return
        }
        appNotificationSettings()
    }

    private fun openNotificationSettings() {
        if (Build.VERSION.SDK_INT >= 33 && !shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS) && !Prefs.firstLaunch) {
            runCatching { appNotificationSettings() }.onFailure { notifPermission.launch(Manifest.permission.POST_NOTIFICATIONS) }
        } else if (Build.VERSION.SDK_INT >= 33) {
            notifPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
    }

    companion object {
        const val ACTION_RESUME = "app.ferry.android.RESUME"
    }
}
