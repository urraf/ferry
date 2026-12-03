package app.ferry.android.ui

import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.Send
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material.icons.rounded.AttachFile
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.Delete
import androidx.compose.material.icons.rounded.Link
import androidx.compose.material.icons.rounded.MoreVert
import androidx.compose.material.icons.rounded.PhoneAndroid
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.Settings
import androidx.compose.material.icons.rounded.Share
import androidx.compose.material.icons.rounded.Speed
import androidx.compose.material.icons.rounded.TipsAndUpdates
import androidx.compose.material.icons.rounded.WifiOff
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExtendedFloatingActionButton
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.ferry.android.Dir
import app.ferry.android.Fmt
import app.ferry.android.LocalAddr
import app.ferry.android.NetStatus
import app.ferry.android.Peer
import app.ferry.android.Transfer

class HomeState(
    val name: String,
    val addrs: List<LocalAddr>,
    val receiving: Boolean,
    val peers: List<Peer>,
    val transfers: List<Transfer>,
    val scanning: Boolean,
    /** Show the "you're on 2.4 GHz" tip. */
    val slowWifi: Boolean,
    /** Last file transfer received while the app was open (in-app card). */
    val received: Transfer?,
    /** Live network state ("Not connected to Wi-Fi" card). */
    val net: NetStatus = NetStatus(true, false, addrs),
)

class HomeActions(
    val setReceiving: (Boolean) -> Unit,
    val pickFiles: (Peer) -> Unit,
    val sendText: (Peer, String) -> Unit,
    val openSend: () -> Unit,
    val refresh: () -> Unit,
    val addDevice: (String) -> Unit,
    val removeManual: (Peer) -> Unit,
    val openSettings: () -> Unit,
    val openGuide: () -> Unit,
    val openShareFerry: () -> Unit,
    val dismissReceived: () -> Unit,
    val transfer: (Transfer) -> TransferActions,
    val canResume: (Transfer) -> Boolean,
    val clearFinished: () -> Unit,
)

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
fun HomeScreen(st: HomeState, actions: HomeActions) {
    var showAdd by remember { mutableStateOf(false) }
    var textFor by remember { mutableStateOf<Peer?>(null) }
    var menuFor by remember { mutableStateOf<String?>(null) }
    var overflow by remember { mutableStateOf(false) }
    val noPeersHint = rememberNoPeersHint(st.peers.isEmpty(), st.net.usable)

    Scaffold(
        modifier = Modifier.windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal)),
        topBar = {
            // Header + Receiving switch are pinned: they never scroll away, at any size or font scale.
            Column {
                TopAppBar(
                    title = { Text("Ferry", fontWeight = FontWeight.SemiBold, maxLines = 1) },
                    actions = {
                        if (st.scanning) Box(Modifier.size(48.dp), contentAlignment = Alignment.Center) {
                            CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                        } else IconButton(onClick = actions.refresh) { Icon(Icons.Rounded.Refresh, "Refresh") }
                        IconButton(onClick = { showAdd = true }) { Icon(Icons.Rounded.Add, "Add device by IP") }
                        Box {
                            IconButton(onClick = { overflow = true }) { Icon(Icons.Rounded.MoreVert, "More") }
                            DropdownMenu(expanded = overflow, onDismissRequest = { overflow = false }) {
                                DropdownMenuItem(text = { Text("Share Ferry with a friend") }, leadingIcon = { Icon(Icons.Rounded.Share, null) },
                                    onClick = { overflow = false; actions.openShareFerry() })
                                DropdownMenuItem(text = { Text("Setup guide") }, leadingIcon = { Icon(Icons.Rounded.TipsAndUpdates, null) },
                                    onClick = { overflow = false; actions.openGuide() })
                                DropdownMenuItem(text = { Text("Settings") }, leadingIcon = { Icon(Icons.Rounded.Settings, null) },
                                    onClick = { overflow = false; actions.openSettings() })
                            }
                        }
                    },
                    colors = TopAppBarDefaults.topAppBarColors(containerColor = MaterialTheme.colorScheme.surface),
                )
                ReceivingBar(st.name, st.receiving, actions.setReceiving)
            }
        },
        floatingActionButton = {
            ExtendedFloatingActionButton(
                onClick = actions.openSend,
                icon = { Icon(Icons.AutoMirrored.Rounded.Send, null) },
                text = { Text("Send", maxLines = 1) },
            )
        },
    ) { pad ->
        PullToRefreshBox(
            isRefreshing = st.scanning,
            onRefresh = actions.refresh,
            modifier = Modifier.padding(top = pad.calculateTopPadding()).fillMaxSize(),
        ) {
            LazyColumn(
                Modifier.fillMaxSize(),
                contentPadding = PaddingValues(bottom = pad.calculateBottomPadding() + 96.dp),
            ) {
                // No usable local network: the guidance card comes before everything else.
                if (!st.net.usable) item(key = "nonet") {
                    NoNetworkCard(st.net.mobileData, Modifier.padding(horizontal = 16.dp, vertical = 6.dp))
                }
                // Running / paused transfers first: always visible without scrolling past the devices.
                val current = st.transfers.filter { !it.finished || it.state == app.ferry.android.TState.PAUSED }
                val past = st.transfers - current.toSet()
                if (current.isNotEmpty()) {
                    item { SectionHeader("In progress", Modifier.padding(top = 4.dp)) }
                    items(current, key = { it.id }) { t ->
                        Box(Modifier.padding(horizontal = 16.dp, vertical = 5.dp)) { TransferCard(t, actions.transfer(t), canResume = actions.canResume(t)) }
                    }
                }
                if (st.addrs.isNotEmpty()) item { AddressRow(st.addrs) }
                if (st.slowWifi) item { SlowWifiBanner() }

                item {
                    SectionHeader("Nearby devices", Modifier.padding(top = 4.dp)) {
                        if (st.scanning) Text("Scanning…", style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.primary)
                        else if (st.peers.isNotEmpty()) Radar(Modifier.size(18.dp))
                    }
                }
                if (st.scanning) item { LinearProgressIndicator(Modifier.fillMaxWidth().padding(horizontal = 20.dp)) }
                if (st.peers.isEmpty()) {
                    item { EmptyDevices(usable = st.net.usable, onAdd = { showAdd = true }) }
                    if (noPeersHint) item {
                        NoPeersHint(st.addrs, Modifier.padding(horizontal = 16.dp, vertical = 6.dp))
                    }
                } else {
                    item {
                        DevicesLayout(st.peers) { p, row ->
                                Box {
                                    val out = st.transfers.firstOrNull { it.dir == Dir.OUT && it.peerKey == p.id }
                                    if (row) DeviceRow(p, out, onClick = { actions.pickFiles(p) }, onLongClick = { menuFor = p.id })
                                    else DeviceTile(p, out, onClick = { actions.pickFiles(p) }, onLongClick = { menuFor = p.id })
                                    DropdownMenu(expanded = menuFor == p.id, onDismissRequest = { menuFor = null }) {
                                        DropdownMenuItem(text = { Text("Send files") }, leadingIcon = { Icon(Icons.Rounded.AttachFile, null) },
                                            onClick = { menuFor = null; actions.pickFiles(p) })
                                        DropdownMenuItem(text = { Text("Send text or link") }, leadingIcon = { Icon(Icons.Rounded.Link, null) },
                                            onClick = { menuFor = null; textFor = p })
                                        if (p.manual) DropdownMenuItem(text = { Text("Remove") }, leadingIcon = { Icon(Icons.Rounded.Delete, null) },
                                            onClick = { menuFor = null; actions.removeManual(p) })
                                    }
                                }
                        }
                    }
                    item {
                        Text(
                            "Tap a device to send files · long-press for text or links",
                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
                            modifier = Modifier.padding(horizontal = 20.dp, vertical = 4.dp),
                        )
                    }
                }

                if (past.isNotEmpty()) {
                    item {
                        SectionHeader("Recent transfers", Modifier.padding(top = 16.dp)) {
                            TextButton(onClick = actions.clearFinished) { Text("Clear") }
                        }
                    }
                    items(past, key = { it.id }) { t ->
                        Box(Modifier.padding(horizontal = 16.dp, vertical = 5.dp)) { TransferCard(t, actions.transfer(t), canResume = actions.canResume(t)) }
                    }
                }
            }
            // In-app "received" card (AirDrop-like), above the FAB
            AnimatedVisibility(
                st.received != null,
                modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = pad.calculateBottomPadding() + 84.dp),
                enter = slideInVertically { it }, exit = slideOutVertically { it },
            ) {
                st.received?.let { ReceivedCard(it, actions.transfer(it), actions.dismissReceived) }
            }
        }
    }

    if (showAdd) AddDeviceDialog(onDismiss = { showAdd = false }, onAdd = { showAdd = false; actions.addDevice(it) })
    textFor?.let { p ->
        SendTextDialog(p.name, onDismiss = { textFor = null }, onSend = { textFor = null; actions.sendText(p, it) })
    }
}

@Composable
private fun ReceivingBar(name: String, receiving: Boolean, onToggle: (Boolean) -> Unit) {
    val cs = MaterialTheme.colorScheme
    val bg by animateColorAsState(if (receiving) cs.primaryContainer else cs.surfaceContainerHigh, label = "bg")
    val fg = if (receiving) cs.onPrimaryContainer else cs.onSurface
    Surface(
        color = bg, shape = RoundedCornerShape(22.dp),
        modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp),
        onClick = { onToggle(!receiving) },
    ) {
        Row(Modifier.padding(start = 18.dp, end = 12.dp, top = 10.dp, bottom = 10.dp), verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Rounded.PhoneAndroid, null, tint = fg, modifier = Modifier.size(22.dp))
            Spacer(Modifier.width(12.dp))
            Column(Modifier.weight(1f)) {
                Text(if (receiving) "Receiving: On" else "Receiving: Off", style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.SemiBold, color = fg, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(if (receiving) "Visible as $name" else "Turn on to receive files", style = MaterialTheme.typography.bodySmall,
                    color = fg.copy(alpha = 0.75f), maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            Switch(checked = receiving, onCheckedChange = onToggle)
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun AddressRow(addrs: List<LocalAddr>) {
    FlowRow(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 6.dp), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Text("This phone:", style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant)
        addrs.forEach { a ->
            Text("${a.label}: ${a.ip}", style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurface, maxLines = 1)
        }
    }
}

@Composable
private fun SlowWifiBanner() {
    Surface(
        color = MaterialTheme.colorScheme.tertiaryContainer, shape = RoundedCornerShape(16.dp),
        modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp),
    ) {
        Row(Modifier.padding(14.dp), verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Rounded.Speed, null, tint = MaterialTheme.colorScheme.onTertiaryContainer)
            Spacer(Modifier.width(12.dp))
            Text(
                "You're on 2.4 GHz Wi-Fi — connect to your 5 GHz network for up to 5× faster transfers",
                style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onTertiaryContainer,
            )
        }
    }
}

@Composable
private fun ReceivedCard(t: Transfer, a: TransferActions, onDismiss: () -> Unit) {
    val cs = MaterialTheme.colorScheme
    Surface(
        shape = RoundedCornerShape(24.dp), color = cs.inverseSurface, tonalElevation = 8.dp, shadowElevation = 8.dp,
        modifier = Modifier.padding(horizontal = 16.dp).widthIn(max = 560.dp).fillMaxWidth(),
    ) {
        Column(Modifier.padding(start = 18.dp, end = 6.dp, top = 12.dp, bottom = 6.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Rounded.CheckCircle, null, tint = cs.inversePrimary)
                Spacer(Modifier.width(12.dp))
                Column(Modifier.weight(1f)) {
                    Text("Received from ${t.peerName}", style = MaterialTheme.typography.titleSmall, color = cs.inverseOnSurface,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text("${t.title} · ${Fmt.bytes(t.total)}", style = MaterialTheme.typography.bodySmall,
                        color = cs.inverseOnSurface.copy(alpha = 0.8f), maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                IconButton(onClick = onDismiss) { Icon(Icons.Rounded.Close, "Dismiss", tint = cs.inverseOnSurface) }
            }
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                TextButton(onClick = { a.showFolder(); onDismiss() }) { Text("Show folder", color = cs.inversePrimary, maxLines = 1) }
                if (t.fileCount == 1) TextButton(onClick = { a.open(); onDismiss() }) { Text("Open", color = cs.inversePrimary, maxLines = 1) }
                if (t.installable != null) TextButton(onClick = { a.install(); onDismiss() }) { Text("Install", color = cs.inversePrimary, maxLines = 1) }
            }
        }
    }
}

@Composable
private fun EmptyDevices(usable: Boolean, onAdd: () -> Unit) {
    Column(
        Modifier.fillMaxWidth().padding(horizontal = 32.dp, vertical = 12.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        if (usable) Radar(Modifier.size(120.dp)) // continuous scanning animation while the list is empty
        else Icon(Icons.Rounded.WifiOff, null, tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(56.dp))
        Spacer(Modifier.height(12.dp))
        Text(if (usable) "Looking for devices…" else "No devices without a network",
            style = MaterialTheme.typography.titleMedium, textAlign = TextAlign.Center)
        Spacer(Modifier.height(4.dp))
        Text(
            if (usable) "Open Ferry on your other device on the same Wi-Fi or hotspot. Pull down to scan again."
            else "Nearby devices appear here once this phone is on Wi-Fi or its hotspot is on.",
            style = MaterialTheme.typography.bodyMedium, textAlign = TextAlign.Center,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Spacer(Modifier.height(8.dp))
        FilledTonalButton(onClick = onAdd) { Text("Add device by IP") }
    }
}
