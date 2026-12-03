package app.ferry.android.ui

import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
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
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.Send
import androidx.compose.material.icons.rounded.Android
import androidx.compose.material.icons.rounded.BatteryChargingFull
import androidx.compose.material.icons.rounded.Laptop
import androidx.compose.material.icons.rounded.Notifications
import androidx.compose.material.icons.rounded.PhoneAndroid
import androidx.compose.material.icons.rounded.Share
import androidx.compose.material.icons.rounded.Wifi
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp

// ------------------------------------------------------------------ Share Ferry with a friend

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ShareFerryScreen(version: String, onBack: () -> Unit, onSendNearby: () -> Unit, onShareApk: () -> Unit) {
    BackHandler(onBack = onBack)
    Scaffold(modifier = Modifier.windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal)), topBar = {
        TopAppBar(
            title = { Text("Share Ferry with a friend", maxLines = 1) },
            navigationIcon = { IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Rounded.ArrowBack, "Back") } },
        )
    }) { pad ->
        Column(
            Modifier.padding(pad).fillMaxSize().verticalScroll(rememberScrollState()).padding(horizontal = 16.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            ActionCard(Icons.AutoMirrored.Rounded.Send, "Send Ferry app to a nearby device",
                "Sends Ferry-$version.apk with Ferry, to a phone that's already visible nearby.", "Choose device", onSendNearby)
            ActionCard(Icons.Rounded.Share, "Share Ferry APK…",
                "Use WhatsApp, Bluetooth, email or anything else in the share sheet.", "Share", onShareApk)
            Text("Instructions for your friend", style = MaterialTheme.typography.titleSmall, color = MaterialTheme.colorScheme.primary,
                fontWeight = FontWeight.SemiBold, modifier = Modifier.padding(top = 8.dp, start = 4.dp))
            InfoCard(Icons.Rounded.Android, "Android",
                "Open the APK. If asked, allow “Install unknown apps” for the app you opened it with, then tap Install.")
            InfoCard(Icons.Rounded.Laptop, "Mac",
                "Get Ferry for Mac and drag it to Applications. Then right-click Ferry → Open → Open.\n" +
                    "On macOS 15 or later, if it's still blocked: System Settings → Privacy & Security → “Open Anyway”.\n" +
                    "When asked, allow Local Network.")
            Spacer(Modifier.navigationBarsPadding())
        }
    }
}

@Composable
private fun ActionCard(icon: ImageVector, title: String, body: String, button: String, onClick: () -> Unit) {
    Surface(shape = RoundedCornerShape(20.dp), color = MaterialTheme.colorScheme.surfaceContainerHigh, modifier = Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(icon, null, tint = MaterialTheme.colorScheme.primary)
                Spacer(Modifier.width(12.dp))
                Text(title, style = MaterialTheme.typography.titleMedium, modifier = Modifier.weight(1f))
            }
            Spacer(Modifier.height(6.dp))
            Text(body, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            Spacer(Modifier.height(10.dp))
            FilledTonalButton(onClick = onClick, modifier = Modifier.align(Alignment.End)) { Text(button, maxLines = 1) }
        }
    }
}

@Composable
private fun InfoCard(icon: ImageVector, title: String, body: String) {
    Surface(shape = RoundedCornerShape(20.dp), color = MaterialTheme.colorScheme.surfaceContainer, modifier = Modifier.fillMaxWidth()) {
        Row(Modifier.padding(16.dp)) {
            Icon(icon, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
            Spacer(Modifier.width(12.dp))
            Column {
                Text(title, style = MaterialTheme.typography.titleSmall)
                Spacer(Modifier.height(4.dp))
                Text(body, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }
}

// ------------------------------------------------------------------ Setup guide (onboarding)

class GuideState(
    val name: String,
    val notificationsAllowed: Boolean,
    val fullScreenAllowed: Boolean,
    val batteryUnrestricted: Boolean,
    val addrs: String,
)

class GuideActions(
    val rename: (String) -> Unit,
    val requestNotifications: () -> Unit,
    val fullScreenSettings: () -> Unit,
    val battery: () -> Unit,
    val finish: () -> Unit,
)

/** First-launch setup in 4 short steps; reopened from the menu as "Setup guide". */
@Composable
fun GuideScreen(st: GuideState, a: GuideActions) {
    var page by remember { mutableIntStateOf(0) }
    var name by remember { mutableStateOf(st.name) }
    BackHandler { if (page > 0) page-- else a.finish() }
    val pages = 4
    Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.surface) {
        Column(Modifier.fillMaxSize().systemBarsPadding().imePadding()) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                Text("Step ${page + 1} of $pages", style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.weight(1f).padding(start = 12.dp))
                TextButton(onClick = a.finish) { Text("Skip") }
            }
            Column(
                Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 28.dp, vertical = 12.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                Box(Modifier.widthIn(max = 520.dp)) {
                    when (page) {
                        0 -> Page(Icons.Rounded.PhoneAndroid, "Name this phone", "This is how it appears on your Mac and other devices.") {
                            OutlinedTextField(value = name, onValueChange = { name = it.take(63) }, singleLine = true,
                                label = { Text("Device name") }, modifier = Modifier.fillMaxWidth())
                        }
                        1 -> Page(Icons.Rounded.Notifications, "Allow notifications",
                            "So Ferry can pop up when someone sends you files, with Accept and Decline, even when the app is closed.") {
                            if (st.notificationsAllowed) Text("✓ Notifications are on", color = MaterialTheme.colorScheme.primary)
                            else Button(onClick = a.requestNotifications) { Text("Allow notifications") }
                            if (!app.ferry.android.BuildConfig.PLAY_BUILD && !st.fullScreenAllowed) {
                                Spacer(Modifier.height(12.dp))
                                Text("Optional: show incoming files over the lock screen, like a call.",
                                    style = MaterialTheme.typography.bodyMedium, textAlign = TextAlign.Center,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                                TextButton(onClick = a.fullScreenSettings) { Text("Allow full-screen alerts") }
                            }
                        }
                        2 -> Page(Icons.Rounded.BatteryChargingFull, "Keep receiving in the background",
                            "Optional. Xiaomi / HyperOS and some other phones stop apps in the background, so files can't arrive " +
                                "while the screen is off. Allow Ferry to run without battery restrictions.") {
                            if (st.batteryUnrestricted) Text("✓ Ferry can run in the background", color = MaterialTheme.colorScheme.primary)
                            else FilledTonalButton(onClick = a.battery) { Text("Open battery settings") }
                            Spacer(Modifier.height(8.dp))
                            Text("On Xiaomi, also set Battery saver → “No restrictions” and allow Autostart for Ferry.",
                                style = MaterialTheme.typography.bodySmall, textAlign = TextAlign.Center,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        else -> Page(Icons.Rounded.Wifi, "Open Ferry on your Mac",
                            "Use the same Wi-Fi network, or connect the Mac to this phone's hotspot. Devices appear automatically.") {
                            if (st.addrs.isNotEmpty()) Text("This phone: ${st.addrs}", style = MaterialTheme.typography.bodyMedium,
                                textAlign = TextAlign.Center)
                        }
                    }
                }
            }
            Row(Modifier.fillMaxWidth().padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.weight(1f)) { if (page > 0) TextButton(onClick = { page-- }) { Text("Back") } }
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    repeat(pages) { i ->
                        Surface(shape = CircleShape, color = if (i == page) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.outlineVariant,
                            modifier = Modifier.size(8.dp)) {}
                    }
                }
                Box(Modifier.weight(1f), contentAlignment = Alignment.CenterEnd) { Button(onClick = {
                    if (page == 0 && name.isNotBlank()) a.rename(name)
                    if (page < pages - 1) page++ else a.finish()
                }) { Text(if (page < pages - 1) "Next" else "Done") } }
            }
        }
    }
}

@Composable
private fun Page(icon: ImageVector, title: String, body: String, content: @Composable () -> Unit) {
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
        Surface(shape = CircleShape, color = MaterialTheme.colorScheme.primaryContainer, modifier = Modifier.size(84.dp)) {
            Box(contentAlignment = Alignment.Center) { Icon(icon, null, Modifier.size(40.dp), tint = MaterialTheme.colorScheme.onPrimaryContainer) }
        }
        Spacer(Modifier.height(20.dp))
        Text(title, style = MaterialTheme.typography.headlineSmall, textAlign = TextAlign.Center, fontWeight = FontWeight.SemiBold)
        Spacer(Modifier.height(10.dp))
        Text(body, style = MaterialTheme.typography.bodyLarge, textAlign = TextAlign.Center, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Spacer(Modifier.height(20.dp))
        content()
    }
}
