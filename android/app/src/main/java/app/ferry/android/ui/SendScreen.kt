package app.ferry.android.ui

import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.windowInsetsPadding
import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Image
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.rounded.Android
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.Folder
import androidx.compose.material.icons.rounded.InsertDriveFile
import androidx.compose.material.icons.rounded.Link
import androidx.compose.material.icons.rounded.PhotoLibrary
import androidx.compose.material.icons.rounded.Search
import androidx.compose.material3.Button
import androidx.compose.material3.Checkbox
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.PrimaryScrollableTabRow
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Tab
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.ferry.android.AppEntry
import app.ferry.android.Apps
import app.ferry.android.BuildConfig
import app.ferry.android.Fmt
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

class PickedFile(val uri: Uri, val name: String, val size: Long?, val media: Boolean)

/** Everything chosen in the Send picker (survives switching tabs). */
class SendSelection {
    val files = mutableStateListOf<PickedFile>()
    val apps = mutableStateMapOf<String, AppEntry>()
    var text by mutableStateOf("")
    var tab by mutableIntStateOf(0)
    var showSystem by mutableStateOf(false)
    var query by mutableStateOf("")
    var appList by mutableStateOf<List<AppEntry>?>(null)

    val isText get() = tab == 3
    val count get() = files.size + apps.size
    val bytes get() = files.sumOf { it.size ?: 0L } + apps.values.sumOf { it.size }
    fun clear() { files.clear(); apps.clear(); text = "" }
}

class SendScreenActions(
    val back: () -> Unit,
    val pickFiles: () -> Unit,
    val pickMedia: () -> Unit,
    val next: () -> Unit,
)

private val TABS = listOf("Files", "Photos & Videos", "Apps", "Text / Link")

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SendScreen(sel: SendSelection, a: SendScreenActions) {
    BackHandler(onBack = a.back)
    Scaffold(
        modifier = Modifier.windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal)),
        topBar = {
            Column {
                TopAppBar(
                    title = { Text("Send", fontWeight = FontWeight.SemiBold) },
                    navigationIcon = { IconButton(onClick = a.back) { Icon(Icons.AutoMirrored.Rounded.ArrowBack, "Back") } },
                )
                PrimaryScrollableTabRow(selectedTabIndex = sel.tab, edgePadding = 12.dp) {
                    TABS.forEachIndexed { i, t ->
                        Tab(selected = sel.tab == i, onClick = { sel.tab = i }, text = { Text(t, maxLines = 1) })
                    }
                }
            }
        },
        bottomBar = { SelectionBar(sel, a.next) },
    ) { pad ->
        Box(Modifier.padding(pad).fillMaxSize()) {
            when (sel.tab) {
                0 -> PickedList(sel, media = false, empty = "Choose any files from your phone, Drive or SD card.",
                    button = "Browse files", icon = Icons.Rounded.Folder, onPick = a.pickFiles)
                1 -> PickedList(sel, media = true, empty = "Choose photos and videos with the system photo picker.",
                    button = "Choose photos & videos", icon = Icons.Rounded.PhotoLibrary, onPick = a.pickMedia)
                2 -> AppsTab(sel)
                else -> Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(20.dp)) {
                    Text("Send a note or a link. It's copied to the other device's clipboard.",
                        style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Spacer(Modifier.height(12.dp))
                    TextComposer(sel.text, { sel.text = it })
                }
            }
        }
    }
}

@Composable
private fun SelectionBar(sel: SendSelection, next: () -> Unit) {
    Surface(tonalElevation = 3.dp, color = MaterialTheme.colorScheme.surfaceContainer) {
        Row(
            Modifier.fillMaxWidth().navigationBarsPadding().imePadding().padding(horizontal = 16.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            val (label, enabled) = if (sel.isText) {
                (if (sel.text.isBlank()) "Nothing to send yet" else "Text · ${sel.text.length} characters") to sel.text.isNotBlank()
            } else {
                (if (sel.count == 0) "Nothing selected" else "${Fmt.count(sel.count, "item")} · ${Fmt.bytes(sel.bytes)}") to (sel.count > 0)
            }
            Text(label, style = MaterialTheme.typography.titleSmall, modifier = Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
            Spacer(Modifier.width(8.dp))
            Button(onClick = next, enabled = enabled) { Text("Choose device", maxLines = 1) }
        }
    }
}

@Composable
private fun PickedList(
    sel: SendSelection, media: Boolean, empty: String, button: String,
    icon: androidx.compose.ui.graphics.vector.ImageVector, onPick: () -> Unit,
) {
    val items = sel.files.filter { it.media == media }
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(vertical = 12.dp)) {
        item {
            Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 8.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                if (items.isEmpty()) {
                    Icon(icon, null, Modifier.size(56.dp), tint = MaterialTheme.colorScheme.primary)
                    Spacer(Modifier.height(10.dp))
                    Text(empty, style = MaterialTheme.typography.bodyMedium, textAlign = TextAlign.Center,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Spacer(Modifier.height(14.dp))
                }
                FilledTonalButton(onClick = onPick) {
                    Icon(icon, null, Modifier.size(18.dp)); Spacer(Modifier.width(8.dp))
                    Text(if (items.isEmpty()) button else "Add more", maxLines = 1)
                }
            }
        }
        items(items, key = { it.uri.toString() }) { f ->
            Row(Modifier.fillMaxWidth().padding(start = 20.dp, end = 8.dp, top = 4.dp, bottom = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                Icon(if (media) Icons.Rounded.PhotoLibrary else Icons.Rounded.InsertDriveFile, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
                Spacer(Modifier.width(14.dp))
                Column(Modifier.weight(1f)) {
                    Text(f.name, style = MaterialTheme.typography.bodyLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(f.size?.let { Fmt.bytes(it) } ?: "Unknown size", style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                IconButton(onClick = { sel.files.remove(f) }) { Icon(Icons.Rounded.Close, "Remove") }
            }
        }
    }
}

@Composable
private fun AppsTab(sel: SendSelection) {
    val ctx = LocalContext.current
    LaunchedEffect(Unit) {
        if (sel.appList == null) sel.appList = withContext(Dispatchers.IO) { Apps.load(ctx) }
    }
    val all = sel.appList
    val q = sel.query.trim().lowercase()
    val shown = all?.filter { (sel.showSystem || !it.system) && (q.isEmpty() || it.label.lowercase().contains(q) || it.pkg.contains(q)) }
    // Search + filter scroll with the list, so the list keeps its room in landscape / small screens.
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(bottom = 12.dp)) {
        item(key = "search") {
            OutlinedTextField(
                value = sel.query, onValueChange = { sel.query = it }, singleLine = true,
                leadingIcon = { Icon(Icons.Rounded.Search, null) },
                placeholder = { Text("Search apps") },
                trailingIcon = { if (sel.query.isNotEmpty()) IconButton(onClick = { sel.query = "" }) { Icon(Icons.Rounded.Close, "Clear") } },
                modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp),
            )
        }
        // Play build: only launchable apps are visible (no QUERY_ALL_PACKAGES), so there is no system-app toggle.
        if (!BuildConfig.PLAY_BUILD) item(key = "filter") {
            Row(Modifier.padding(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilterChip(selected = sel.showSystem, onClick = { sel.showSystem = !sel.showSystem }, label = { Text("Show system apps") })
            }
        }
        if (shown == null) {
            item(key = "loading") { Box(Modifier.fillMaxWidth().padding(32.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator() } }
        } else if (shown.isEmpty()) {
            item(key = "empty") {
                Text("No apps found", Modifier.fillMaxWidth().padding(32.dp), textAlign = TextAlign.Center,
                    color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        } else {
            items(shown, key = { it.pkg }) { app ->
                val checked = sel.apps.containsKey(app.pkg)
                Row(
                    Modifier.fillMaxWidth().clickable { if (checked) sel.apps.remove(app.pkg) else sel.apps[app.pkg] = app }
                        .padding(start = 16.dp, end = 8.dp, top = 6.dp, bottom = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    AppIcon(app.pkg)
                    Spacer(Modifier.width(14.dp))
                    Column(Modifier.weight(1f)) {
                        Text(app.label, style = MaterialTheme.typography.bodyLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text(
                            "${app.version} · ${Fmt.bytes(app.size)}" + if (app.splits.isNotEmpty()) " · ${app.splits.size + 1} APKs" else "",
                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
                            maxLines = 1, overflow = TextOverflow.Ellipsis,
                        )
                    }
                    Checkbox(checked = checked, onCheckedChange = { if (it) sel.apps[app.pkg] = app else sel.apps.remove(app.pkg) })
                }
                HorizontalDivider(Modifier.padding(start = 70.dp), color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.4f))
            }
        }
    }
}

@Composable
private fun AppIcon(pkg: String) {
    val ctx = LocalContext.current
    val px = with(LocalDensity.current) { 40.dp.roundToPx() }
    val bmp by produceState<ImageBitmap?>(null, pkg) {
        value = withContext(Dispatchers.IO) { Apps.icon(ctx, pkg, px)?.asImageBitmap() }
    }
    Box(Modifier.size(40.dp).clip(RoundedCornerShape(10.dp)), contentAlignment = Alignment.Center) {
        val b = bmp
        if (b != null) Image(b, null, Modifier.size(40.dp))
        else Icon(Icons.Rounded.Android, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}
