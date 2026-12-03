package app.ferry.android

import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.launch

/**
 * Foreground service (type specialUse) that keeps the process alive while Receiving is On
 * (receiver socket + discovery) and while any send/receive is running, so leaving the
 * share sheet or the app never kills a transfer.
 */
class FerryService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private var receiverOn = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        if (!goForeground()) { stopSelf(); return }
        Discovery.acquire("service")
        combine(Prefs.receiving, Sender.activeCount) { r, n -> r to n }
            .distinctUntilChanged()
            .onEach { (receiving, _) ->
                setReceiver(receiving)
                goForeground()
                if (!needed()) stopSelf()
            }.launchIn(scope)
        Prefs.name.drop(1).onEach {
            Discovery.refreshAdvertisement()
            goForeground()
        }.launchIn(scope)
    }

    private fun setReceiver(on: Boolean) {
        if (on == receiverOn) return
        receiverOn = on
        scope.launch(Dispatchers.IO) {
            if (on) {
                val port = Receiver.start()
                Discovery.setAdvertising(port)
            } else {
                Discovery.setAdvertising(null)
                Receiver.stop()
            }
        }
    }

    private fun goForeground(): Boolean = try {
        ServiceCompat.startForeground(
            this, Notifs.ID_SERVICE, Notifs.serviceNotification(this, Prefs.receiving.value),
            if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE else 0
        )
        true
    } catch (e: Exception) {
        // e.g. ForegroundServiceStartNotAllowedException when (re)started from the background
        Log.w("FerryService", "startForeground failed", e)
        false
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (!needed()) { stopSelf(); return START_NOT_STICKY }
        return START_STICKY
    }

    override fun onDestroy() {
        scope.cancel()
        if (receiverOn) {
            Discovery.setAdvertising(null)
            Receiver.stop()
        }
        Discovery.release("service")
        super.onDestroy()
    }

    companion object {
        private val main = Handler(Looper.getMainLooper())
        private val syncRunnable = Runnable { appCtx?.let { sync(it) } }
        @Volatile private var appCtx: Context? = null

        fun needed() = Prefs.receiving.value || Sender.activeCount.value > 0 || Transfers.anyActive

        /** Start or stop the service to match Receiving + running transfers. */
        fun sync(ctx: Context) {
            val i = Intent(ctx, FerryService::class.java)
            if (needed()) {
                // Allowed from the foreground (activity, notification action). From the background
                // (Android 12+) this throws; transfers then simply run without the service.
                runCatching { ContextCompat.startForegroundService(ctx, i) }
                    .onFailure { Log.w("FerryService", "start failed: ${it.message}") }
            } else {
                ctx.stopService(i)
            }
        }

        /** Debounced sync from any thread (transfer started/ended). */
        fun syncLater(ctx: Context) {
            appCtx = ctx.applicationContext
            main.removeCallbacks(syncRunnable)
            main.postDelayed(syncRunnable, 300)
        }
    }
}
