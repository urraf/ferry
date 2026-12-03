package app.ferry.android

import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.provider.Settings
import android.util.Log
import android.widget.Toast

/** Buttons on the "Not connected to Wi-Fi" card: open the OS Wi-Fi panel / hotspot (tethering) settings. */
object NetSettings {
    fun openWifi(ctx: Context) {
        val tries = buildList {
            add(Intent(Settings.Panel.ACTION_WIFI)) // API 29+: in-app bottom panel
            add(Intent(Settings.ACTION_WIFI_SETTINGS))
        }
        if (!startFirst(ctx, tries)) Toast.makeText(ctx, "Open Settings › Wi-Fi", Toast.LENGTH_LONG).show()
    }

    fun openHotspot(ctx: Context) {
        val tries = listOf(
            Intent("android.settings.TETHER_SETTINGS"),
            Intent().setComponent(ComponentName("com.android.settings", "com.android.settings.TetherSettings")),
            Intent(Settings.ACTION_WIRELESS_SETTINGS),
        )
        if (!startFirst(ctx, tries)) Toast.makeText(ctx, "Open Settings › Hotspot & tethering", Toast.LENGTH_LONG).show()
    }

    private fun startFirst(ctx: Context, intents: List<Intent>): Boolean {
        for (i in intents) {
            if (ctx !is android.app.Activity) i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            if (i.resolveActivity(ctx.packageManager) == null) continue
            try {
                ctx.startActivity(i)
                return true
            } catch (e: ActivityNotFoundException) {
                Log.w("Ferry", "settings intent failed: $i", e)
            } catch (e: SecurityException) {
                Log.w("Ferry", "settings intent not allowed: $i", e)
            }
        }
        return false
    }
}
