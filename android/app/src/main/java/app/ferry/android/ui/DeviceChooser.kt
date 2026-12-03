package app.ferry.android.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.Send
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.ferry.android.Peer
import app.ferry.android.TState
import app.ferry.android.Transfer
import app.ferry.android.Fmt

class ChooserState(
    val title: String,
    val summary: String,
    val icon: ImageVector?,
    val peers: List<Peer>,
    val scanning: Boolean,
    /** Outgoing transfer per peer id started from this chooser (for status rings). */
    val outgoing: Map<String, Transfer>,
    val selected: Set<String>,
    /** Live network state: without a usable network the guidance replaces the empty device list. */
    val net: app.ferry.android.NetStatus = app.ferry.android.NetStatus(true, false, emptyList()),
)

class ChooserActions(
    val toggle: (Peer) -> Unit,
    val refresh: () -> Unit,
    val addByIp: () -> Unit,
    val send: () -> Unit,
    val close: () -> Unit,
    val cancelAll: () -> Unit,
)

/** Nearby devices (multi-select) + Refresh + scanning indicator + Add by IP + Send. Scrolls when tall. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
fun DeviceChooserContent(st: ChooserState, a: ChooserActions, modifier: Modifier = Modifier) {
    val cs = MaterialTheme.colorScheme
    Column(modifier) {
        Row(Modifier.padding(start = 20.dp, end = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            if (st.icon != null) {
                Surface(shape = RoundedCornerShape(14.dp), color = cs.secondaryContainer, modifier = Modifier.size(44.dp)) {
                    Box(contentAlignment = Alignment.Center) { Icon(st.icon, null, tint = cs.onSecondaryContainer) }
                }
                Spacer(Modifier.width(12.dp))
            }
            Column(Modifier.weight(1f)) {
                Text(st.title, style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold,
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(st.summary, style = MaterialTheme.typography.bodyMedium, color = cs.onSurfaceVariant,
                    maxLines = 2, overflow = TextOverflow.Ellipsis)
            }
            if (st.scanning) Box(Modifier.size(48.dp), contentAlignment = Alignment.Center) {
                CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.5.dp)
            } else IconButton(onClick = a.refresh) { Icon(Icons.Rounded.Refresh, "Refresh") }
        }
        Spacer(Modifier.height(8.dp))
        if (!st.net.usable) {
            NoNetworkCard(st.net.mobileData, Modifier.padding(horizontal = 16.dp, vertical = 4.dp))
            Spacer(Modifier.height(4.dp))
        }
        val noPeersHint = rememberNoPeersHint(st.peers.isEmpty(), st.net.usable)
        if (st.scanning && st.net.usable) {
            Text("Scanning…", style = MaterialTheme.typography.labelMedium, color = cs.primary, modifier = Modifier.padding(horizontal = 20.dp))
            LinearProgressIndicator(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 4.dp))
        }
        Column(Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState())) {
            if (st.peers.isEmpty() && !st.net.usable) {
                // the card above already says what to do; no empty "Looking for…" radar
            } else if (st.peers.isEmpty()) {
                Column(Modifier.fillMaxWidth().padding(vertical = 12.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                    Radar(Modifier.size(96.dp))
                    Spacer(Modifier.height(8.dp))
                    Text("Looking for nearby devices…", style = MaterialTheme.typography.titleSmall, textAlign = TextAlign.Center)
                    Text(
                        "Open Ferry on your other device on the same Wi-Fi or hotspot",
                        style = MaterialTheme.typography.bodySmall, color = cs.onSurfaceVariant, textAlign = TextAlign.Center,
                        modifier = Modifier.padding(horizontal = 24.dp),
                    )
                }
                if (noPeersHint) NoPeersHint(st.net.addrs, Modifier.padding(horizontal = 16.dp, vertical = 6.dp))
            } else {
                DevicesLayout(st.peers) { p, row ->
                    if (row) DeviceRow(p, st.outgoing[p.id], onClick = { a.toggle(p) }, selected = p.id in st.selected)
                    else DeviceTile(p, st.outgoing[p.id], onClick = { a.toggle(p) }, selected = p.id in st.selected)
                }
            }
            val status = st.outgoing.values.firstOrNull { it.state == TState.FAILED || it.state == TState.ACTIVE || it.state == TState.PAUSED }
            if (status != null) {
                Text(
                    if (status.state == TState.ACTIVE) "${Fmt.bytes(status.done)} of ${Fmt.bytes(status.total)} · ${Fmt.speed(status.speed)}"
                    else status.message ?: "Failed",
                    style = MaterialTheme.typography.bodySmall,
                    color = if (status.state == TState.ACTIVE) cs.onSurfaceVariant else cs.error,
                    modifier = Modifier.padding(horizontal = 20.dp, vertical = 4.dp),
                    maxLines = 2, overflow = TextOverflow.Ellipsis,
                )
            }
        }
        Spacer(Modifier.height(8.dp))
        val busy = st.outgoing.values.any { !it.finished }
        val anySent = st.outgoing.isNotEmpty()
        Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp), verticalAlignment = Alignment.CenterVertically) {
            TextButton(onClick = a.addByIp) { Text("Add by IP", maxLines = 1) }
            Spacer(Modifier.weight(1f))
            if (busy) TextButton(onClick = a.cancelAll) { Text("Cancel", maxLines = 1) }
            else if (anySent) TextButton(onClick = a.close) { Text("Done", maxLines = 1) }
            Spacer(Modifier.width(4.dp))
            Button(onClick = a.send, enabled = st.selected.isNotEmpty()) {
                Icon(Icons.AutoMirrored.Rounded.Send, null, Modifier.size(18.dp))
                Spacer(Modifier.width(8.dp))
                Text(if (st.selected.size > 1) "Send to ${st.selected.size}" else "Send", maxLines = 1)
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun DeviceChooserSheet(st: ChooserState, a: ChooserActions) {
    val sheet = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    ModalBottomSheet(onDismissRequest = a.close, sheetState = sheet) {
        DeviceChooserContent(st, a, Modifier.navigationBarsPadding().padding(bottom = 12.dp))
    }
}
