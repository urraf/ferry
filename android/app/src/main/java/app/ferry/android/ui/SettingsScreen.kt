package app.ferry.android.ui

import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.rounded.BatteryChargingFull
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.Delete
import androidx.compose.material.icons.rounded.Folder
import androidx.compose.material.icons.rounded.Info
import androidx.compose.material.icons.rounded.Notifications
import androidx.compose.material.icons.rounded.VerifiedUser
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Switch
import androidx.compose.material.icons.automirrored.rounded.VolumeUp
import androidx.compose.material.icons.rounded.Share
import androidx.compose.material.icons.rounded.Vibration
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp

class SettingsState(
    val name: String,
    val trusted: Map<String, String>,
    val batteryUnrestricted: Boolean,
    val notificationsAllowed: Boolean,
    val ip: String?,
    val port: Int,
    val deviceId: String,
    val sounds: Boolean = true,
    val vibrate: Boolean = true,
    val fullScreenAllowed: Boolean = true,
)

class SettingsExtras(
    val setSounds: (Boolean) -> Unit,
    val setVibrate: (Boolean) -> Unit,
    val notificationSettings: () -> Unit,
    val fullScreenSettings: () -> Unit,
    val openGuide: () -> Unit,
    val shareFerry: () -> Unit,
)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsScreen(
    st: SettingsState,
    onBack: () -> Unit,
    onRename: (String) -> Unit,
    onUntrust: (String) -> Unit,
    onBattery: () -> Unit,
    onNotifications: () -> Unit,
    onOpenFolder: () -> Unit,
    extras: SettingsExtras? = null,
) {
    BackHandler(onBack = onBack)
    var name by remember(st.name) { mutableStateOf(st.name) }
    val focus = LocalFocusManager.current
    Scaffold(
        modifier = Modifier.windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal)),
        topBar = {
            TopAppBar(
                title = { Text("Settings") },
                navigationIcon = { IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Rounded.ArrowBack, "Back") } },
            )
        },
    ) { pad ->
        LazyColumn(
            Modifier.fillMaxSize(),
            contentPadding = PaddingValues(top = pad.calculateTopPadding(), bottom = pad.calculateBottomPadding() + 24.dp),
        ) {
            item { SectionHeader("This device") }
            item {
                Column(Modifier.padding(horizontal = 20.dp)) {
                    OutlinedTextField(
                        value = name, onValueChange = { name = it.take(63) }, singleLine = true,
                        label = { Text("Device name") },
                        supportingText = { Text("Shown to nearby devices") },
                        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                        keyboardActions = KeyboardActions(onDone = { onRename(name); focus.clearFocus() }),
                        trailingIcon = {
                            if (name.trim() != st.name && name.isNotBlank())
                                IconButton(onClick = { onRename(name); focus.clearFocus() }) { Icon(Icons.Rounded.Check, "Save") }
                        },
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
            }
            item {
                Card {
                    ListItem(
                        headlineContent = { Text("Received files") },
                        supportingContent = { Text("Download/Ferry") },
                        leadingContent = { Icon(Icons.Rounded.Folder, null) },
                        trailingContent = { TextButton(onClick = onOpenFolder) { Text("Open") } },
                        colors = ListItemDefaults.colors(containerColor = MaterialTheme.colorScheme.surfaceContainerHigh),
                    )
                }
            }

            if (extras != null) {
                item { SectionHeader("Alerts", Modifier.padding(top = 12.dp)) }
                item {
                    Card {
                        ListItem(
                            headlineContent = { Text("Play sounds") },
                            supportingContent = { Text("When files arrive or finish") },
                            leadingContent = { Icon(Icons.AutoMirrored.Rounded.VolumeUp, null) },
                            trailingContent = { Switch(checked = st.sounds, onCheckedChange = extras.setSounds) },
                            colors = ListItemDefaults.colors(containerColor = MaterialTheme.colorScheme.surfaceContainerHigh),
                        )
                    }
                }
                item {
                    Card {
                        ListItem(
                            headlineContent = { Text("Vibrate") },
                            leadingContent = { Icon(Icons.Rounded.Vibration, null) },
                            trailingContent = { Switch(checked = st.vibrate, onCheckedChange = extras.setVibrate) },
                            colors = ListItemDefaults.colors(containerColor = MaterialTheme.colorScheme.surfaceContainerHigh),
                        )
                    }
                }
                item {
                    Card {
                        ListItem(
                            headlineContent = { Text("Notification settings") },
                            supportingContent = { Text("Sounds and pop-ups per type (Incoming files, Completed, …)") },
                            leadingContent = { Icon(Icons.Rounded.Notifications, null) },
                            trailingContent = { TextButton(onClick = extras.notificationSettings) { Text("Open") } },
                            colors = ListItemDefaults.colors(containerColor = MaterialTheme.colorScheme.surfaceContainerHigh),
                        )
                    }
                }
                if (!app.ferry.android.BuildConfig.PLAY_BUILD && !st.fullScreenAllowed) item {
                    Card {
                        ListItem(
                            headlineContent = { Text("Full-screen alerts are off") },
                            supportingContent = { Text("Allow them to see incoming files over the lock screen") },
                            leadingContent = { Icon(Icons.Rounded.Notifications, null) },
                            trailingContent = { TextButton(onClick = extras.fullScreenSettings) { Text("Allow") } },
                            colors = ListItemDefaults.colors(containerColor = MaterialTheme.colorScheme.surfaceContainerHigh),
                        )
                    }
                }
            }

            item { SectionHeader("Trusted devices", Modifier.padding(top = 12.dp)) }
            if (st.trusted.isEmpty()) {
                item {
                    Text(
                        "Devices you choose to “Always accept” appear here. Their files arrive without asking.",
                        style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(horizontal = 20.dp),
                    )
                }
            } else {
                items(st.trusted.entries.toList(), key = { it.key }) { (id, n) ->
                    Card {
                        ListItem(
                            headlineContent = { Text(n) },
                            supportingContent = { Text(id.take(8), style = MaterialTheme.typography.bodySmall) },
                            leadingContent = { Icon(Icons.Rounded.VerifiedUser, null) },
                            trailingContent = { IconButton(onClick = { onUntrust(id) }) { Icon(Icons.Rounded.Delete, "Remove") } },
                            colors = ListItemDefaults.colors(containerColor = MaterialTheme.colorScheme.surfaceContainerHigh),
                        )
                    }
                }
            }

            item { SectionHeader("Reliability", Modifier.padding(top = 12.dp)) }
            item {
                Card {
                    ListItem(
                        headlineContent = { Text("Run in background") },
                        supportingContent = {
                            Text(
                                if (st.batteryUnrestricted) "Allowed — Ferry can receive while the screen is off"
                                else "Some phones stop Ferry in the background. Allow it to keep receiving."
                            )
                        },
                        leadingContent = { Icon(Icons.Rounded.BatteryChargingFull, null) },
                        trailingContent = { if (!st.batteryUnrestricted) TextButton(onClick = onBattery) { Text("Allow") } },
                        colors = ListItemDefaults.colors(containerColor = MaterialTheme.colorScheme.surfaceContainerHigh),
                    )
                }
            }
            if (!st.notificationsAllowed) item {
                Card {
                    ListItem(
                        headlineContent = { Text("Notifications are off") },
                        supportingContent = { Text("Needed to accept incoming files when Ferry is in the background") },
                        leadingContent = { Icon(Icons.Rounded.Notifications, null) },
                        trailingContent = { TextButton(onClick = onNotifications) { Text("Turn on") } },
                        colors = ListItemDefaults.colors(containerColor = MaterialTheme.colorScheme.surfaceContainerHigh),
                    )
                }
            }

            if (extras != null) {
                item { SectionHeader("Help", Modifier.padding(top = 12.dp)) }
                item {
                    Card {
                        ListItem(
                            headlineContent = { Text("Setup guide") },
                            leadingContent = { Icon(Icons.Rounded.Info, null) },
                            trailingContent = { TextButton(onClick = extras.openGuide) { Text("Open") } },
                            colors = ListItemDefaults.colors(containerColor = MaterialTheme.colorScheme.surfaceContainerHigh),
                        )
                    }
                }
                item {
                    Card {
                        ListItem(
                            headlineContent = { Text("Share Ferry with a friend") },
                            leadingContent = { Icon(Icons.Rounded.Share, null) },
                            trailingContent = { TextButton(onClick = extras.shareFerry) { Text("Open") } },
                            colors = ListItemDefaults.colors(containerColor = MaterialTheme.colorScheme.surfaceContainerHigh),
                        )
                    }
                }
            }

            item { SectionHeader("About", Modifier.padding(top = 12.dp)) }
            item {
                Card {
                    ListItem(
                        headlineContent = { Text("Ferry ${app.ferry.android.BuildConfig.VERSION_NAME} · protocol v1.1") },
                        supportingContent = {
                            Text("Address ${st.ip ?: "not on Wi-Fi"}" + (if (st.port > 0) " · port ${st.port}" else "") + "\nID ${st.deviceId.take(8)}")
                        },
                        leadingContent = { Icon(Icons.Rounded.Info, null) },
                        colors = ListItemDefaults.colors(containerColor = MaterialTheme.colorScheme.surfaceContainerHigh),
                    )
                }
            }
            item { Spacer(Modifier.height(16.dp)) }
        }
    }
}

@Composable
private fun Card(content: @Composable () -> Unit) {
    Surface(
        shape = RoundedCornerShape(20.dp),
        color = MaterialTheme.colorScheme.surfaceContainerHigh,
        modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp),
    ) { content() }
}
