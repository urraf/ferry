package app.ferry.android.ui

import android.content.ClipboardManager
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.slideInVertically
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.systemBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.Send
import androidx.compose.material.icons.rounded.Android
import androidx.compose.material.icons.rounded.ArrowDownward
import androidx.compose.material.icons.rounded.ArrowUpward
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.ContentPaste
import androidx.compose.material.icons.rounded.DesktopWindows
import androidx.compose.material.icons.rounded.Wifi
import androidx.compose.material.icons.rounded.WifiOff
import androidx.compose.material.icons.rounded.WifiTethering
import androidx.compose.material.icons.rounded.InsertDriveFile
import androidx.compose.material.icons.rounded.Laptop
import androidx.compose.material.icons.rounded.Monitor
import androidx.compose.material.icons.rounded.Terminal
import androidx.compose.material.icons.rounded.Link
import androidx.compose.material.icons.rounded.Notes
import androidx.compose.material.icons.rounded.Pause
import androidx.compose.material.icons.rounded.PhoneAndroid
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.AssistChip
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.Checkbox
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import app.ferry.android.Dir
import app.ferry.android.Fmt
import app.ferry.android.Offers
import app.ferry.android.Peer
import app.ferry.android.TState
import app.ferry.android.Transfer

/**
 * Icon for a `platform` value: Android phone, MacBook, Windows desktop PC, terminal for the reference
 * CLI, anything else (unknown, Linux, added by IP) a generic computer.
 */
fun platformIcon(platform: String): ImageVector = when (platform.lowercase()) {
    "android" -> Icons.Rounded.PhoneAndroid
    "mac" -> Icons.Rounded.Laptop
    "windows" -> Icons.Rounded.DesktopWindows
    "cli" -> Icons.Rounded.Terminal
    else -> Icons.Rounded.Monitor
}

/** Avatar colors (container, content). Windows PCs get the tertiary tint so they stand apart from the rest. */
@Composable
fun platformColors(platform: String, selected: Boolean = false): Pair<Color, Color> {
    val cs = MaterialTheme.colorScheme
    return when {
        selected -> cs.primary to cs.onPrimary
        platform.equals("windows", ignoreCase = true) -> cs.tertiaryContainer to cs.onTertiaryContainer
        else -> cs.primaryContainer to cs.onPrimaryContainer
    }
}

/**
 * Device name prepared for wrapping: a zero-width space after '-', '_' and '.' so hostnames like
 * "farhans-MacBook-Air" wrap at the separators instead of mid-word.
 */
fun wrappableName(name: String): String = buildString(name.length + 8) {
    for ((i, c) in name.withIndex()) {
        append(c)
        if ((c == '-' || c == '_' || c == '.') && i < name.lastIndex) append('\u200B')
    }
}

/** Name style: breaks between words; a single word longer than the whole width is the only mid-word break. */
private fun nameStyle(base: androidx.compose.ui.text.TextStyle) =
    base.copy(lineBreak = androidx.compose.ui.text.style.LineBreak.Heading, hyphens = androidx.compose.ui.text.style.Hyphens.None)

fun peerIcon(p: Peer): ImageVector = platformIcon(p.platform)

fun platformLabel(p: Peer) = app.ferry.android.NetLogic.platformLabel(p.platform, p.manual)

/** AirDrop-style round device avatar with an outgoing progress ring and an optional selection check. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun DeviceTile(
    peer: Peer,
    outgoing: Transfer?,
    onClick: () -> Unit,
    onLongClick: (() -> Unit)? = null,
    selected: Boolean = false,
    modifier: Modifier = Modifier,
) {
    val cs = MaterialTheme.colorScheme
    Column(
        modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(20.dp))
            .combinedClickable(onClick = onClick, onLongClick = onLongClick)
            .padding(vertical = 10.dp, horizontal = 4.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Box(Modifier.size(76.dp), contentAlignment = Alignment.Center) {
            val st = outgoing?.state
            when (st) {
                TState.CONNECTING, TState.WAITING, TState.RECONNECTING ->
                    CircularProgressIndicator(Modifier.fillMaxSize(), strokeWidth = 3.dp)
                TState.ACTIVE ->
                    CircularProgressIndicator(
                        progress = { outgoing.fraction }, modifier = Modifier.fillMaxSize(),
                        strokeWidth = 4.dp, trackColor = cs.surfaceVariant,
                    )
                else -> {}
            }
            val (bg, fg) = platformColors(peer.platform, selected)
            Surface(shape = CircleShape, color = bg, modifier = Modifier.size(62.dp)) {
                Box(contentAlignment = Alignment.Center) {
                    Icon(peerIcon(peer), platformLabel(peer), tint = fg, modifier = Modifier.size(30.dp))
                }
            }
            if (st == TState.DONE || selected) {
                Surface(
                    shape = CircleShape, color = cs.primary, border = androidx.compose.foundation.BorderStroke(2.dp, cs.surface),
                    modifier = Modifier.align(Alignment.BottomEnd).size(24.dp),
                ) {
                    Box(contentAlignment = Alignment.Center) {
                        Icon(Icons.Rounded.Check, null, tint = cs.onPrimary, modifier = Modifier.size(16.dp))
                    }
                }
            }
        }
        Spacer(Modifier.height(6.dp))
        Text(
            wrappableName(peer.name), style = nameStyle(MaterialTheme.typography.labelLarge), maxLines = 2, softWrap = true,
            overflow = TextOverflow.Ellipsis, textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth(),
        )
        val (status, color) = when (outgoing?.state) {
            null -> platformLabel(peer) to cs.onSurfaceVariant
            TState.CONNECTING -> "Connecting…" to cs.primary
            TState.WAITING -> "Waiting…" to cs.primary
            TState.RECONNECTING -> "Reconnecting…" to cs.primary
            TState.ACTIVE -> "${(outgoing.fraction * 100).toInt()}%" to cs.primary
            TState.DONE -> "Sent" to cs.primary
            TState.DECLINED -> "Declined" to cs.error
            TState.CANCELLED -> platformLabel(peer) to cs.onSurfaceVariant
            TState.FAILED -> "Failed" to cs.error
            TState.PAUSED -> "Paused" to cs.error
        }
        Text(status, style = MaterialTheme.typography.labelSmall, color = color, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

/** Full-width device row (used when there are only a few devices, so long names never break mid-word). */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun DeviceRow(
    peer: Peer,
    outgoing: Transfer?,
    onClick: () -> Unit,
    onLongClick: (() -> Unit)? = null,
    selected: Boolean = false,
    modifier: Modifier = Modifier,
) {
    val cs = MaterialTheme.colorScheme
    Row(
        modifier.fillMaxWidth().clip(RoundedCornerShape(20.dp))
            .combinedClickable(onClick = onClick, onLongClick = onLongClick)
            .padding(horizontal = 8.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(Modifier.size(60.dp), contentAlignment = Alignment.Center) {
            when (outgoing?.state) {
                TState.CONNECTING, TState.WAITING, TState.RECONNECTING ->
                    CircularProgressIndicator(Modifier.fillMaxSize(), strokeWidth = 3.dp)
                TState.ACTIVE -> CircularProgressIndicator(progress = { outgoing.fraction }, modifier = Modifier.fillMaxSize(),
                    strokeWidth = 3.dp, trackColor = cs.surfaceVariant)
                else -> {}
            }
            val (bg, fg) = platformColors(peer.platform, selected)
            Surface(shape = CircleShape, color = bg, modifier = Modifier.size(50.dp)) {
                Box(contentAlignment = Alignment.Center) {
                    Icon(peerIcon(peer), platformLabel(peer), tint = fg, modifier = Modifier.size(26.dp))
                }
            }
        }
        Spacer(Modifier.width(14.dp))
        Column(Modifier.weight(1f)) {
            Text(wrappableName(peer.name), style = nameStyle(MaterialTheme.typography.titleMedium), maxLines = 2, softWrap = true,
                overflow = TextOverflow.Ellipsis)
            val (status, color) = deviceStatus(peer, outgoing)
            Text(status, style = MaterialTheme.typography.bodySmall, color = color, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        if (selected || outgoing?.state == TState.DONE) {
            Spacer(Modifier.width(8.dp))
            Surface(shape = CircleShape, color = cs.primary, modifier = Modifier.size(26.dp)) {
                Box(contentAlignment = Alignment.Center) { Icon(Icons.Rounded.Check, null, tint = cs.onPrimary, modifier = Modifier.size(18.dp)) }
            }
        }
    }
}

@Composable
private fun deviceStatus(peer: Peer, outgoing: Transfer?): Pair<String, androidx.compose.ui.graphics.Color> {
    val cs = MaterialTheme.colorScheme
    return when (outgoing?.state) {
        null -> platformLabel(peer) + (if (peer.manual) "" else " · ${peer.host}") to cs.onSurfaceVariant
        TState.CONNECTING -> "Connecting…" to cs.primary
        TState.WAITING -> "Waiting for them to accept…" to cs.primary
        TState.RECONNECTING -> "Reconnecting…" to cs.primary
        TState.ACTIVE -> "Sending · ${(outgoing.fraction * 100).toInt()}%" to cs.primary
        TState.DONE -> "✓ Sent" to cs.primary
        TState.DECLINED -> "Declined" to cs.error
        TState.CANCELLED -> platformLabel(peer) to cs.onSurfaceVariant
        TState.FAILED -> "Failed" to cs.error
        TState.PAUSED -> "Paused" to cs.error
    }
}

/**
 * Nearby devices: full-width rows for up to 3 devices, otherwise a grid of tiles at least 150 dp wide
 * that share the row width evenly (2 columns on a phone, more on wide screens).
 * [item] gets (peer, asRow).
 */
@OptIn(androidx.compose.foundation.layout.ExperimentalLayoutApi::class)
@Composable
fun DevicesLayout(peers: List<Peer>, modifier: Modifier = Modifier, item: @Composable (Peer, Boolean) -> Unit) {
    if (peers.size <= 3) {
        Column(modifier.fillMaxWidth().padding(horizontal = 8.dp)) { peers.forEach { item(it, true) } }
    } else {
        androidx.compose.foundation.layout.BoxWithConstraints(modifier.fillMaxWidth().padding(horizontal = 8.dp)) {
            val cols = (maxWidth / TILE_MIN_WIDTH).toInt().coerceAtLeast(1)
            val w = maxWidth / cols
            androidx.compose.foundation.layout.FlowRow(Modifier.fillMaxWidth(), maxItemsInEachRow = cols) {
                peers.forEach { Box(Modifier.width(w)) { item(it, false) } }
            }
        }
    }
}

private val TILE_MIN_WIDTH = 150.dp

/** Expanding rings shown while searching. */
@Composable
fun Radar(modifier: Modifier = Modifier) {
    val color = MaterialTheme.colorScheme.primary
    val t = rememberInfiniteTransition(label = "radar")
    val phase by t.animateFloat(
        0f, 1f, infiniteRepeatable(tween(2400, easing = LinearEasing), RepeatMode.Restart), label = "phase"
    )
    Canvas(modifier) {
        val maxR = size.minDimension / 2
        for (i in 0 until 3) {
            val p = (phase + i / 3f) % 1f
            drawCircle(color.copy(alpha = (1f - p) * 0.45f), radius = maxR * (0.25f + 0.75f * p), style = Stroke(width = 3.dp.toPx()))
        }
        drawCircle(color, radius = maxR * 0.14f)
    }
}

class TransferActions(
    val cancel: () -> Unit,
    val dismiss: () -> Unit,
    val open: () -> Unit,
    val copy: () -> Unit,
    val resume: () -> Unit,
    val install: () -> Unit,
    val showFolder: () -> Unit,
)

@Composable
fun TransferCard(t: Transfer, a: TransferActions, canResume: Boolean = false) {
    val cs = MaterialTheme.colorScheme
    val bad = t.state == TState.FAILED || t.state == TState.DECLINED
    Card(
        colors = CardDefaults.cardColors(containerColor = cs.surfaceContainerHigh),
        shape = RoundedCornerShape(20.dp),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(Modifier.padding(start = 16.dp, end = 6.dp, top = 12.dp, bottom = 8.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                val icon = when {
                    t.text != null -> if (Offers.singleUrl(t.text) != null) Icons.Rounded.Link else Icons.Rounded.Notes
                    t.state == TState.PAUSED -> Icons.Rounded.Pause
                    t.installable != null -> Icons.Rounded.Android
                    t.dir == Dir.IN -> Icons.Rounded.ArrowDownward
                    else -> Icons.Rounded.ArrowUpward
                }
                Box(
                    Modifier.size(40.dp).clip(CircleShape)
                        .background(if (bad) cs.errorContainer else cs.secondaryContainer),
                    contentAlignment = Alignment.Center,
                ) { Icon(icon, null, tint = cs.onSecondaryContainer, modifier = Modifier.size(22.dp)) }
                Spacer(Modifier.width(12.dp))
                Column(Modifier.weight(1f)) {
                    Text(t.title, style = MaterialTheme.typography.titleSmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(who(t), style = MaterialTheme.typography.bodySmall, color = cs.onSurfaceVariant,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(
                        status(t), style = MaterialTheme.typography.bodySmall,
                        color = when {
                            bad || t.state == TState.PAUSED -> cs.error
                            t.state == TState.DONE -> cs.primary
                            else -> cs.onSurface
                        },
                        fontWeight = if (t.finished) FontWeight.Medium else FontWeight.Normal,
                        maxLines = 2, overflow = TextOverflow.Ellipsis,
                    )
                }
                if (t.finished) IconButton(onClick = a.dismiss) { Icon(Icons.Rounded.Close, "Dismiss", tint = cs.onSurfaceVariant) }
            }
            if (!t.finished) {
                Spacer(Modifier.height(10.dp))
                Box(Modifier.padding(end = 10.dp)) {
                    if (t.state == TState.ACTIVE) LinearProgressIndicator(progress = { t.fraction }, Modifier.fillMaxWidth())
                    else LinearProgressIndicator(Modifier.fillMaxWidth())
                }
            } else if (t.state == TState.PAUSED && t.total > 0) {
                Spacer(Modifier.height(10.dp))
                Box(Modifier.padding(end = 10.dp)) { LinearProgressIndicator(progress = { t.fraction }, Modifier.fillMaxWidth()) }
            }
            // action row
            val buttons = buildList<Pair<String, () -> Unit>> {
                when {
                    !t.finished -> add("Cancel" to a.cancel)
                    (t.state == TState.PAUSED || t.state == TState.FAILED) && t.dir == Dir.OUT && canResume ->
                        { add("Cancel" to a.cancel); add("Resume" to a.resume) }
                    t.state == TState.PAUSED && t.dir == Dir.IN -> add("Discard" to a.cancel)
                    t.state == TState.DONE && t.dir == Dir.IN && t.text != null ->
                        add((if (Offers.singleUrl(t.text) != null) "Open" else "Copy") to (if (Offers.singleUrl(t.text) != null) a.open else a.copy))
                    t.state == TState.DONE && t.dir == Dir.IN -> {
                        add("Show folder" to a.showFolder)
                        if (t.fileCount == 1) add("Open" to a.open)
                        if (t.installable != null) add("Install" to a.install)
                    }
                }
            }
            if (buttons.isNotEmpty()) {
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                    buttons.forEachIndexed { i, (label, f) ->
                        if (i == buttons.lastIndex && label in setOf("Resume", "Install", "Open")) {
                            FilledTonalButton(onClick = f, modifier = Modifier.padding(end = 6.dp)) { Text(label, maxLines = 1) }
                        } else TextButton(onClick = f) { Text(label, maxLines = 1) }
                    }
                }
            }
        }
    }
}

private fun eta(t: Transfer): String {
    if (t.speed <= 1) return ""
    val s = ((t.total - t.done) / t.speed).toLong()
    return when {
        s < 1 -> ""
        s < 60 -> " · ${s} s left"
        s < 3600 -> " · ${s / 60} min left"
        else -> " · ${s / 3600} h ${(s % 3600) / 60} min left"
    }
}

/** Line 1 = who, line 2 = clear status. */
private fun who(t: Transfer) = if (t.dir == Dir.IN) "From ${t.peerName}" else "To ${t.peerName}"

private fun status(t: Transfer): String = when (t.state) {
    TState.CONNECTING -> "Connecting…"
    TState.WAITING -> "Waiting for them to accept…"
    TState.RECONNECTING -> "Reconnecting… · ${(t.fraction * 100).toInt()}% done"
    TState.ACTIVE -> (t.note?.let { "$it " } ?: "") + "${(t.fraction * 100).toInt()}% · ${Fmt.speed(t.speed)}" + eta(t)
    TState.DONE -> when {
        t.text != null -> if (t.dir == Dir.IN) "✓ Received · copied to clipboard" else "✓ Delivered"
        t.dir == Dir.IN -> "✓ Received · ${Fmt.bytes(t.total)} · ${Fmt.speed(t.avgSpeed)}"
        else -> "✓ Sent · ${Fmt.bytes(t.total)} · ${Fmt.speed(t.avgSpeed)}"
    }
    TState.DECLINED -> "✕ ${t.message ?: "Declined"}"
    TState.CANCELLED -> "Cancelled"
    TState.FAILED -> "✕ Failed · ${t.message ?: "unknown error"}"
    TState.PAUSED -> "Paused" + (if (t.done > 0) " at ${(t.fraction * 100).toInt()}%" else "") + (t.message?.let { " · $it" } ?: "")
}

/**
 * AirDrop-style incoming popup: slides up from the bottom, scrolls when taller than the screen,
 * Accept / Decline always visible.
 */
@Composable
fun OfferDialog(p: Offers.Pending) {
    Dialog(
        onDismissRequest = {},
        properties = DialogProperties(usePlatformDefaultWidth = false, dismissOnClickOutside = false, decorFitsSystemWindows = false),
    ) {
        Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.35f)).systemBarsPadding(), contentAlignment = Alignment.BottomCenter) {
            var visible by remember(p.key) { mutableStateOf(false) }
            LaunchedEffect(p.key) { visible = true }
            AnimatedVisibility(visible, enter = slideInVertically { it } + fadeIn()) {
                Surface(
                    shape = RoundedCornerShape(28.dp),
                    color = MaterialTheme.colorScheme.surfaceContainerLow,
                    tonalElevation = 6.dp,
                    modifier = Modifier.padding(12.dp).widthIn(max = 560.dp).fillMaxWidth(),
                ) { OfferContent(p) }
            }
        }
    }
}

@Composable
fun OfferContent(p: Offers.Pending) {
    var always by remember(p.key) { mutableStateOf(false) }
    val o = p.offer
    val cs = MaterialTheme.colorScheme
    Column(Modifier.padding(top = 20.dp, bottom = 12.dp)) {
        Column(
            Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState()).padding(horizontal = 20.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                val (avBg, avFg) = platformColors(o.platform)
                Surface(shape = CircleShape, color = avBg, modifier = Modifier.size(52.dp)) {
                    Box(contentAlignment = Alignment.Center) {
                        Icon(
                            platformIcon(o.platform), app.ferry.android.NetLogic.platformLabel(o.platform),
                            tint = avFg, modifier = Modifier.size(28.dp),
                        )
                    }
                }
                Spacer(Modifier.width(14.dp))
                Column(Modifier.weight(1f)) {
                    Text(o.senderName, style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text("wants to share ${Offers.describe(o).replaceFirstChar { it.lowercase() }}",
                        style = MaterialTheme.typography.bodyMedium, color = cs.onSurfaceVariant, maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
            }
            Spacer(Modifier.height(14.dp))
            if (o.text != null) {
                Surface(shape = RoundedCornerShape(14.dp), color = cs.surfaceContainerHigh, modifier = Modifier.fillMaxWidth()) {
                    Text(o.text.take(600), style = MaterialTheme.typography.bodyMedium, maxLines = 8, overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.padding(12.dp))
                }
            } else {
                o.files.take(8).forEach {
                    Row(Modifier.padding(vertical = 3.dp), verticalAlignment = Alignment.CenterVertically) {
                        Icon(if (it.name.endsWith(".apk", true)) Icons.Rounded.Android else Icons.Rounded.InsertDriveFile, null,
                            tint = cs.onSurfaceVariant, modifier = Modifier.size(18.dp))
                        Spacer(Modifier.width(8.dp))
                        Text(it.name, style = MaterialTheme.typography.bodyMedium, maxLines = 1, overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f))
                        Spacer(Modifier.width(8.dp))
                        Text(Fmt.bytes(it.size), style = MaterialTheme.typography.bodySmall, color = cs.onSurfaceVariant, maxLines = 1)
                    }
                }
                if (o.files.size > 8) Text("+${o.files.size - 8} more", style = MaterialTheme.typography.bodySmall, color = cs.onSurfaceVariant)
            }
            Spacer(Modifier.height(6.dp))
            Row(verticalAlignment = Alignment.CenterVertically) {
                Checkbox(checked = always, onCheckedChange = { always = it })
                Text("Always accept from this device", style = MaterialTheme.typography.bodyMedium)
            }
        }
        Row(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 4.dp), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            OutlinedButton(onClick = { Offers.decide(p.key, false) }, modifier = Modifier.weight(1f).heightIn(min = 48.dp)) { Text("Decline") }
            Button(onClick = { Offers.decide(p.key, true, always) }, modifier = Modifier.weight(1f).heightIn(min = 48.dp)) { Text("Accept") }
        }
    }
}

@Composable
fun SendTextDialog(peerName: String, onDismiss: () -> Unit, onSend: (String) -> Unit) {
    var text by remember { mutableStateOf("") }
    AlertDialog(
        onDismissRequest = onDismiss,
        icon = { Icon(Icons.Rounded.Link, null) },
        title = { Text("Send text or link") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                Text("To $peerName", style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
                Spacer(Modifier.height(12.dp))
                TextComposer(text, { text = it })
            }
        },
        confirmButton = {
            FilledTonalButton(onClick = { onSend(text) }, enabled = text.isNotBlank()) {
                Icon(Icons.AutoMirrored.Rounded.Send, null, Modifier.size(18.dp))
                Spacer(Modifier.width(8.dp)); Text("Send")
            }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
    )
}

@Composable
fun TextComposer(text: String, onChange: (String) -> Unit, modifier: Modifier = Modifier) {
    val ctx = LocalContext.current
    Column(modifier) {
        OutlinedTextField(
            value = text, onValueChange = onChange,
            placeholder = { Text("Type or paste a link…") },
            modifier = Modifier.fillMaxWidth().heightIn(min = 120.dp, max = 260.dp),
        )
        Spacer(Modifier.height(8.dp))
        AssistChip(
            onClick = {
                val cm = ctx.getSystemService(ClipboardManager::class.java)
                cm.primaryClip?.getItemAt(0)?.coerceToText(ctx)?.toString()?.let(onChange)
            },
            label = { Text("Paste") },
            leadingIcon = { Icon(Icons.Rounded.ContentPaste, null, Modifier.size(18.dp)) },
        )
    }
}

@Composable
fun AddDeviceDialog(onDismiss: () -> Unit, onAdd: (String) -> Unit) {
    var text by remember { mutableStateOf("") }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Add device by IP") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(
                    "If a device doesn't appear automatically, enter the IP address shown in Ferry on that device.",
                    style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                OutlinedTextField(
                    value = text, onValueChange = { text = it.trim() }, singleLine = true,
                    label = { Text("IP address") }, placeholder = { Text("192.168.1.20 or 192.168.1.20:47000") },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        },
        confirmButton = {
            FilledTonalButton(onClick = { onAdd(text) }, enabled = app.ferry.android.Discovery.parseHostPort(text) != null) { Text("Add") }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
    )
}

@Composable
fun SectionHeader(text: String, modifier: Modifier = Modifier, trailing: @Composable () -> Unit = {}) {
    Row(modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(
            text, style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold,
            color = MaterialTheme.colorScheme.primary, modifier = Modifier.weight(1f),
            maxLines = 1, overflow = TextOverflow.Ellipsis,
        )
        trailing()
    }
}

/**
 * PROTOCOL.md "Network-state guidance": prominent card shown at the top of the home screen, the
 * chooser and the share sheet while the phone has no usable local network.
 */
@Composable
fun NoNetworkCard(mobileData: Boolean, modifier: Modifier = Modifier) {
    val ctx = LocalContext.current
    val cs = MaterialTheme.colorScheme
    Surface(color = cs.errorContainer, shape = RoundedCornerShape(20.dp), modifier = modifier.fillMaxWidth()) {
        Column(Modifier.padding(start = 16.dp, end = 16.dp, top = 14.dp, bottom = 10.dp)) {
            Row(verticalAlignment = Alignment.Top) {
                Icon(Icons.Rounded.WifiOff, null, tint = cs.onErrorContainer, modifier = Modifier.padding(top = 2.dp).size(24.dp))
                Spacer(Modifier.width(12.dp))
                Column(Modifier.weight(1f)) {
                    Text("Not connected to Wi-Fi", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold,
                        color = cs.onErrorContainer)
                    if (mobileData) {
                        Text("Mobile data can't be used for Ferry", style = MaterialTheme.typography.labelLarge,
                            color = cs.onErrorContainer.copy(alpha = 0.85f))
                    }
                    Spacer(Modifier.height(4.dp))
                    Text(
                        "Connect both devices to the same Wi-Fi, or turn on your hotspot and join it from the other device. No internet needed.",
                        style = MaterialTheme.typography.bodyMedium, color = cs.onErrorContainer,
                    )
                }
            }
            Spacer(Modifier.height(8.dp))
            androidx.compose.foundation.layout.FlowRow(
                Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End),
            ) {
                FilledTonalButton(onClick = { app.ferry.android.NetSettings.openWifi(ctx) }) {
                    Icon(Icons.Rounded.Wifi, null, Modifier.size(18.dp)); Spacer(Modifier.width(8.dp)); Text("Wi-Fi settings", maxLines = 1)
                }
                FilledTonalButton(onClick = { app.ferry.android.NetSettings.openHotspot(ctx) }) {
                    Icon(Icons.Rounded.WifiTethering, null, Modifier.size(18.dp)); Spacer(Modifier.width(8.dp)); Text("Turn on hotspot", maxLines = 1)
                }
            }
        }
    }
}

/** "No peer found for ~10 s" hint with this phone's IPs for Add-by-IP. */
@Composable
fun NoPeersHint(addrs: List<app.ferry.android.LocalAddr>, modifier: Modifier = Modifier) {
    val cs = MaterialTheme.colorScheme
    Surface(color = cs.secondaryContainer, shape = RoundedCornerShape(16.dp), modifier = modifier.fillMaxWidth()) {
        Column(Modifier.padding(horizontal = 16.dp, vertical = 12.dp)) {
            Text(
                "Make sure the other device has Ferry open and is on the same Wi-Fi or hotspot",
                style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium, color = cs.onSecondaryContainer,
            )
            if (addrs.isNotEmpty()) {
                Spacer(Modifier.height(6.dp))
                Text(
                    "Still not showing up? On the other device use Add by IP with " +
                        (if (addrs.size == 1) "this phone's address:" else "one of this phone's addresses:"),
                    style = MaterialTheme.typography.bodySmall, color = cs.onSecondaryContainer.copy(alpha = 0.85f),
                )
                addrs.forEach { a ->
                    Text("${a.label}: ${a.ip}", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold,
                        color = cs.onSecondaryContainer)
                }
            }
        }
    }
}

/** True once [peersEmpty] (while on a usable network) has held for ~10 s. */
@Composable
fun rememberNoPeersHint(peersEmpty: Boolean, usable: Boolean): Boolean {
    var show by remember { mutableStateOf(false) }
    LaunchedEffect(peersEmpty, usable) {
        show = false
        if (peersEmpty && usable) { kotlinx.coroutines.delay(10_000); show = true }
    }
    return show
}
