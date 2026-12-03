package app.ferry.android

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log

/** Debug-only test hook (not present in release builds). */
class DebugReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        Prefs.init(context.applicationContext)
        if (intent.action == "app.ferry.android.DEBUG_AUTO_ACCEPT") {
            Offers.debugAutoAcceptAll = intent.getBooleanExtra("on", true)
            Log.i("Ferry", "debug auto-accept-all=${Offers.debugAutoAcceptAll}")
            return
        }
        val id = intent.getStringExtra("id") ?: return
        when (intent.action) {
            "app.ferry.android.DEBUG_TRUST" -> Prefs.trust(id, intent.getStringExtra("name") ?: id)
            "app.ferry.android.DEBUG_UNTRUST" -> Prefs.untrust(id)
        }
        Log.i("Ferry", "debug ${intent.action} id=$id trusted=${Prefs.trusted.value.keys}")
        resultData = "ok"
    }
}
