package app.ferry.android

import android.content.Context
import android.media.AudioAttributes
import android.media.SoundPool
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.os.Build
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.ProcessLifecycleOwner
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow

/** AirDrop-style feedback: our own sounds/haptics when the app is visible (notification channels play them otherwise). */
object Sounds {
    private var pool: SoundPool? = null
    private var incoming = 0
    private var done = 0
    private lateinit var app: Context

    fun init(ctx: Context) {
        app = ctx.applicationContext
        runCatching {
            val p = SoundPool.Builder().setMaxStreams(2).setAudioAttributes(
                AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_NOTIFICATION_EVENT)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build()
            ).build()
            incoming = p.load(app, R.raw.ferry_incoming, 1)
            done = p.load(app, R.raw.ferry_done, 1)
            pool = p
        }
    }

    private fun play(id: Int, vol: Float) {
        if (!Prefs.sounds.value || id == 0) return
        runCatching { pool?.play(id, vol, vol, 1, 0, 1f) }
    }

    fun incoming() { play(incoming, 1f); haptic(longArrayOf(0, 40, 60, 40)) }
    fun done() { play(done, 0.9f); haptic(longArrayOf(0, 30)) }
    /** Subtle, lower volume. */
    fun sent() = play(done, 0.35f)

    fun haptic(pattern: LongArray) {
        if (!Prefs.vibrate.value) return
        runCatching {
            val v = if (Build.VERSION.SDK_INT >= 31) app.getSystemService(VibratorManager::class.java).defaultVibrator
            else @Suppress("DEPRECATION") app.getSystemService(Vibrator::class.java)
            v.vibrate(VibrationEffect.createWaveform(pattern, -1))
        }
    }
}

/** Whether any Ferry activity is visible. */
object AppState {
    @Volatile var foreground = false
        private set

    fun init() {
        ProcessLifecycleOwner.get().lifecycle.addObserver(object : DefaultLifecycleObserver {
            override fun onStart(owner: LifecycleOwner) { foreground = true }
            override fun onStop(owner: LifecycleOwner) { foreground = false }
        })
    }
}

/** One-shot UI events (the in-app "Received" card). */
object AppEvents {
    private val _received = MutableSharedFlow<Transfer>(extraBufferCapacity = 4)
    val received: SharedFlow<Transfer> = _received
    fun received(t: Transfer) { _received.tryEmit(t) }
}
