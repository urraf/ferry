package app.ferry.android

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.provider.OpenableColumns
import android.util.Log
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.slideInVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Description
import androidx.compose.material.icons.rounded.Link
import androidx.compose.material.icons.rounded.Notes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.key
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import androidx.core.content.IntentCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.ferry.android.ui.AddDeviceDialog
import app.ferry.android.ui.ChooserActions
import app.ferry.android.ui.ChooserState
import app.ferry.android.ui.DeviceChooserContent
import app.ferry.android.ui.FerryTheme
import app.ferry.android.ui.OfferDialog
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** The share-sheet target: choose one or more nearby devices and Send. Sends keep running after it closes. */
class ShareActivity : ComponentActivity() {
    private var uris: List<Uri> = emptyList()
    private var text: String? = null
    private var debugSources: List<SendSource>? = null
    private var generation = 0

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        start(intent)
    }

    private fun start(intent: Intent) {
        debugSources = null
        parse(intent)
        if (BuildConfig.DEBUG) {
            // Debug-only test hook: send installed apps' APKs exactly like the Apps tab does.
            intent.getStringExtra("ferry_auto_apps")?.let { pkgs ->
                val wanted = pkgs.split(',').map { it.trim() }.toSet()
                debugSources = Apps.load(this).filter { it.pkg in wanted }.flatMap { Apps.sources(it) }
            }
        }
        if (uris.isEmpty() && text.isNullOrEmpty() && debugSources.isNullOrEmpty()) {
            Toast.makeText(this, "Nothing to send", Toast.LENGTH_SHORT).show()
            finish(); return
        }
        // Keep read access for Resume after a restart where the provider allows it.
        Sender.persistAccess(this, uris)
        FerryService.sync(this)

        val autoPeer = if (BuildConfig.DEBUG) intent.getStringExtra("ferry_auto_peer") else null
        val autoHost = if (BuildConfig.DEBUG) intent.getStringExtra("ferry_auto_host") else null

        val gen = ++generation
        setContent {
            key(gen) { FerryTheme {
                val peers by Discovery.peers.collectAsStateWithLifecycle()
                val scanning by Discovery.scanning.collectAsStateWithLifecycle()
                val net by Discovery.netStatus.collectAsStateWithLifecycle()
                val transfers by Transfers.list.collectAsStateWithLifecycle()
                val offers by Offers.pending.collectAsStateWithLifecycle()
                val sent = remember { mutableStateMapOf<String, Int>() }
                val selected = remember { mutableStateMapOf<String, Boolean>() }
                var summary by remember { mutableStateOf(initialSummary()) }
                var showAdd by remember { mutableStateOf(false) }

                fun send(p: Peer) {
                    val existing = sent[p.id]?.let { id -> transfers.firstOrNull { it.id == id } }
                    if (existing != null && !existing.finished) return
                    sent[p.id] = when {
                        debugSources != null -> Sender.send(this, p, debugSources!!)
                        uris.isNotEmpty() -> Sender.sendUris(this, p, uris)
                        else -> Sender.sendText(this, p, text!!)
                    }
                }

                LaunchedEffect(Unit) { summary = withContext(Dispatchers.IO) { computeSummary() } }
                LaunchedEffect(peers) {
                    if (peers.size == 1 && selected.isEmpty() && sent.isEmpty()) selected[peers[0].id] = true
                    if (sent.isNotEmpty()) return@LaunchedEffect
                    val match = when {
                        autoHost != null -> Discovery.parseHostPort(autoHost)?.let { (h, port) ->
                            peers.firstOrNull { it.host == h && it.port == port } ?: Peer("manual:$h:$port", h, "unknown", h, port, manual = true)
                        }
                        autoPeer != null -> peers.firstOrNull { it.name.contains(autoPeer, true) || it.id == autoPeer }
                        else -> null
                    }
                    if (match != null) { Log.i("Ferry", "debug auto-send to ${match.name}"); send(match) }
                }

                BackHandler { finish() }
                Box(
                    Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.4f))
                        .clickable(remember { MutableInteractionSource() }, null) { finish() }
                        .statusBarsPadding(),
                ) {
                    var visible by remember { mutableStateOf(false) }
                    LaunchedEffect(Unit) { visible = true }
                    AnimatedVisibility(visible, Modifier.align(Alignment.BottomCenter), enter = slideInVertically { it }) {
                        Surface(
                            shape = RoundedCornerShape(topStart = 28.dp, topEnd = 28.dp),
                            color = MaterialTheme.colorScheme.surfaceContainerLow,
                            modifier = Modifier.widthIn(max = 640.dp).fillMaxWidth()
                                .clickable(remember { MutableInteractionSource() }, null) {},
                        ) {
                            Column(Modifier.navigationBarsPadding().padding(top = 10.dp, bottom = 12.dp)) {
                                Box(
                                    Modifier.align(Alignment.CenterHorizontally).size(width = 36.dp, height = 4.dp)
                                        .clip(CircleShape).background(MaterialTheme.colorScheme.outlineVariant),
                                )
                                Spacer(Modifier.height(14.dp))
                                DeviceChooserContent(
                                    ChooserState(
                                        title = "Send with Ferry",
                                        summary = summary,
                                        icon = when {
                                            uris.isNotEmpty() || debugSources != null -> Icons.Rounded.Description
                                            Offers.singleUrl(text) != null -> Icons.Rounded.Link
                                            else -> Icons.Rounded.Notes
                                        },
                                        peers = peers, scanning = scanning,
                                        outgoing = sent.mapNotNull { (pid, tid) -> transfers.firstOrNull { it.id == tid }?.let { pid to it } }.toMap(),
                                        selected = selected.filterValues { it }.keys,
                                        net = net,
                                    ),
                                    ChooserActions(
                                        toggle = { p -> selected[p.id] = selected[p.id] != true },
                                        refresh = { Discovery.refresh() },
                                        addByIp = { showAdd = true },
                                        send = {
                                            peers.filter { selected[it.id] == true }.forEach { send(it) }
                                            selected.clear()
                                        },
                                        close = { finish() },
                                        cancelAll = { sent.values.forEach { Transfers.cancel(it) } },
                                    ),
                                )
                            }
                        }
                    }
                }
                if (showAdd) AddDeviceDialog(onDismiss = { showAdd = false }, onAdd = {
                    showAdd = false
                    Prefs.addManual(it)
                })
                offers.firstOrNull()?.let { OfferDialog(it) }
            } }
        }
    }

    /** A new share while the sheet is open: start over with the new content (running sends continue). */
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        start(intent)
    }

    override fun onStart() {
        super.onStart()
        Discovery.acquire("share")
    }

    override fun onStop() {
        Discovery.release("share")
        super.onStop()
    }

    private fun parse(i: Intent) {
        val list = mutableListOf<Uri>()
        when (i.action) {
            Intent.ACTION_SEND -> {
                IntentCompat.getParcelableExtra(i, Intent.EXTRA_STREAM, Uri::class.java)?.let { list += it }
            }
            Intent.ACTION_SEND_MULTIPLE -> {
                IntentCompat.getParcelableArrayListExtra(i, Intent.EXTRA_STREAM, Uri::class.java)?.let { list += it }
            }
        }
        if (list.isEmpty() && BuildConfig.DEBUG) {
            // Debug-only test hook: `am` can't build EXTRA_STREAM lists; accept a comma-separated list.
            i.getStringExtra("ferry_uris")?.split(',')?.filter { it.isNotBlank() }?.forEach { list += Uri.parse(it.trim()) }
        }
        if (list.isEmpty()) {
            i.clipData?.let { cd -> for (k in 0 until cd.itemCount) cd.getItemAt(k).uri?.let { list += it } }
        }
        uris = list.distinct()
        if (uris.isEmpty()) {
            text = i.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
                ?: i.clipData?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(this)?.toString()
        }
    }

    private fun initialSummary(): String = when {
        debugSources != null -> Fmt.count(debugSources!!.size, "file")
        uris.isNotEmpty() -> Fmt.count(uris.size, "item")
        else -> text.orEmpty().take(120)
    }

    private fun computeSummary(): String {
        if (debugSources != null) return initialSummary()
        if (uris.isEmpty()) return text.orEmpty().take(200)
        var total = 0L
        var known = true
        var first: String? = null
        for (u in uris) {
            runCatching {
                contentResolver.query(u, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
                    if (c.moveToFirst()) {
                        if (first == null) first = c.getString(0)
                        if (c.isNull(1)) known = false else total += c.getLong(1)
                    }
                }
            }.onFailure { known = false }
        }
        val name = first ?: (uris.first().lastPathSegment?.substringAfterLast('/') ?: "1 item")
        val what = if (uris.size == 1) name else "$name and ${uris.size - 1} more"
        return if (known) "$what · ${Fmt.bytes(total)}" else what
    }
}
