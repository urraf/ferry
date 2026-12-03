package app.ferry.android

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.widget.Toast

/** Notification actions. */
class ActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            ACCEPT -> Offers.decide(intent.getIntExtra("key", -1), accept = true)
            ALWAYS -> Offers.decide(intent.getIntExtra("key", -1), accept = true, always = true)
            DECLINE -> Offers.decide(intent.getIntExtra("key", -1), accept = false)
            CANCEL -> Transfers.cancel(intent.getIntExtra("id", -1))
            COPY -> {
                Receiver.copyText(context, intent.getStringExtra("text") ?: return)
                Toast.makeText(context, "Copied", Toast.LENGTH_SHORT).show()
            }
            STOP_RECEIVING -> {
                Prefs.setReceiving(false)
                FerryService.sync(context)
            }
        }
    }

    companion object {
        const val ACCEPT = "app.ferry.android.ACCEPT"
        const val ALWAYS = "app.ferry.android.ALWAYS"
        const val DECLINE = "app.ferry.android.DECLINE"
        const val CANCEL = "app.ferry.android.CANCEL"
        const val COPY = "app.ferry.android.COPY"
        const val STOP_RECEIVING = "app.ferry.android.STOP_RECEIVING"
    }
}
