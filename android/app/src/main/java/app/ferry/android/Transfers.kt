package app.ferry.android

import android.content.Context
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import java.io.Closeable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

enum class Dir { IN, OUT }
enum class TState { CONNECTING, WAITING, ACTIVE, RECONNECTING, DONE, FAILED, CANCELLED, DECLINED, PAUSED }

const val APK_MIME = "application/vnd.android.package-archive"

data class Transfer(
    val id: Int,
    val dir: Dir,
    val peerKey: String,
    val peerName: String,
    val title: String,
    val fileCount: Int,
    val total: Long,
    val done: Long = 0,
    val speed: Double = 0.0,
    val state: TState = TState.CONNECTING,
    val message: String? = null,
    val uris: List<Uri> = emptyList(),
    val mimes: List<String?> = emptyList(),
    /** Final relative names (e.g. "MyApp 1.2/base.apk") of received files, parallel to [uris]. */
    val names: List<String> = emptyList(),
    val text: String? = null,
    val startedAt: Long = SystemClock.elapsedRealtime(),
    val dataStartedAt: Long = 0,
    /** Bytes already present when the data phase started (resume); excluded from the speed average. */
    val resumedFrom: Long = 0,
    val finishedAt: Long = 0,
    /** Shown instead of the generic state label (e.g. "Resuming…"). */
    val note: String? = null,
) {
    val finished get() = state == TState.DONE || state == TState.FAILED || state == TState.CANCELLED ||
        state == TState.DECLINED || state == TState.PAUSED
    val fraction: Float get() = if (total <= 0) (if (state == TState.DONE) 1f else 0f) else (done.toDouble() / total).toFloat().coerceIn(0f, 1f)
    /** Average speed over the data phase. */
    val avgSpeed: Double get() {
        val end = if (finishedAt > 0) finishedAt else SystemClock.elapsedRealtime()
        val ms = end - dataStartedAt
        return if (dataStartedAt <= 0 || ms <= 0) 0.0 else (done - resumedFrom).coerceAtLeast(0) * 1000.0 / ms
    }

    /** The received APK to offer "Install" for: a single .apk, or a folder holding base.apk + splits. */
    val installable: InstallTarget? get() {
        if (dir != Dir.IN || state != TState.DONE || uris.isEmpty()) return null
        val apks = uris.indices.filter { i ->
            mimes.getOrNull(i) == APK_MIME || names.getOrNull(i)?.endsWith(".apk", true) == true
        }
        if (apks.isEmpty()) return null
        if (apks.size == 1 && uris.size == 1) return InstallTarget(listOf(uris[apks[0]]), split = false)
        if (apks.size == uris.size && names.any { it.substringAfterLast('/') == "base.apk" }) {
            val folders = names.map { it.substringBeforeLast('/', "") }.toSet()
            if (folders.size == 1 && folders.first().isNotEmpty()) return InstallTarget(apks.map { uris[it] }, split = true)
        }
        if (apks.size == 1) return InstallTarget(listOf(uris[apks[0]]), split = false)
        return null
    }
}

data class InstallTarget(val uris: List<Uri>, val split: Boolean)

/** All transfers (both directions), observable by the UI and notifications. */
object Transfers {
    private const val TAG = "FerryTransfers"
    private val ids = AtomicInteger(1)
    private val _list = MutableStateFlow<List<Transfer>>(emptyList())
    val list: StateFlow<List<Transfer>> = _list

    private val closers = ConcurrentHashMap<Int, MutableSet<Closeable>>()
    private val jobs = ConcurrentHashMap<Int, Job>()
    private val cancelled = ConcurrentHashMap.newKeySet<Int>()
    private val lastNotif = ConcurrentHashMap<Int, Long>()
    /** Callbacks run when the user cancels / discards (sender job cleanup, receiver partial deletion). */
    private val onCancel = ConcurrentHashMap<Int, () -> Unit>()

    private lateinit var app: Context
    private var wakeLock: PowerManager.WakeLock? = null
    private val wifiLocks = mutableListOf<WifiManager.WifiLock>()
    private val lockHolders = HashSet<Int>()

    fun init(ctx: Context) { app = ctx.applicationContext }

    fun create(t: (Int) -> Transfer): Int {
        val id = ids.getAndIncrement()
        val tr = t(id)
        _list.update { old ->
            val l = listOf(tr) + old
            if (l.size > 50) l.filterIndexed { i, x -> i < 50 || !x.finished } else l
        }
        if (!tr.finished) holdLocks(id, true)
        return id
    }

    fun get(id: Int) = _list.value.firstOrNull { it.id == id }

    fun update(id: Int, f: (Transfer) -> Transfer) {
        var updated: Transfer? = null
        var wasFinished = false
        _list.update { l ->
            l.map {
                if (it.id == id) {
                    wasFinished = it.finished
                    f(it).also { n -> updated = n }
                } else it
            }
        }
        val t = updated ?: return
        if (wasFinished && t.finished) return
        if (t.finished) {
            closers.remove(id); jobs.remove(id); lastNotif.remove(id)
            if (t.state != TState.PAUSED && t.state != TState.FAILED) onCancel.remove(id)
            holdLocks(id, false)
            Notifs.transferFinished(app, t)
        } else {
            if (wasFinished) { cancelled -= id; holdLocks(id, true) }
            val now = SystemClock.elapsedRealtime()
            val last = lastNotif[id] ?: 0
            if (now - last >= 500 || t.state != TState.ACTIVE) {
                lastNotif[id] = now
                Notifs.transferProgress(app, t)
            }
        }
    }

    fun finish(id: Int, state: TState, message: String? = null, uris: List<Uri>? = null) = update(id) {
        it.copy(state = state, message = message, uris = uris ?: it.uris, finishedAt = SystemClock.elapsedRealtime(), speed = 0.0)
    }

    fun attach(id: Int, c: Closeable) {
        closers.getOrPut(id) { ConcurrentHashMap.newKeySet() }.add(c)
        if (id in cancelled) runCatching { c.close() }
    }

    fun detach(id: Int, c: Closeable) { closers[id]?.remove(c) }

    fun attachJob(id: Int, j: Job) { jobs[id] = j }

    fun setOnCancel(id: Int, f: (() -> Unit)?) { if (f == null) onCancel.remove(id) else onCancel[id] = f }

    fun isCancelled(id: Int) = id in cancelled

    /** User cancel (or discard of a paused transfer). */
    fun cancel(id: Int) {
        cancelled += id
        closers.remove(id)?.forEach { runCatching { it.close() } }
        jobs[id]?.cancel()
        onCancel.remove(id)?.let { runCatching(it).onFailure { e -> Log.w(TAG, "cancel cleanup", e) } }
        val t = get(id)
        if (t != null && (!t.finished || t.state == TState.PAUSED || t.state == TState.FAILED)) {
            if (t.finished) {
                // PAUSED/FAILED -> CANCELLED: no lock bookkeeping needed
                _list.update { l -> l.map { if (it.id == id) it.copy(state = TState.CANCELLED, message = "Cancelled") else it } }
                Notifs.cancel(app, Notifs.transferNotifId(id))
            } else finish(id, TState.CANCELLED, "Cancelled")
        }
    }

    fun dismiss(id: Int) {
        val t = get(id) ?: return
        if ((t.state == TState.PAUSED || t.state == TState.FAILED) && t.dir == Dir.OUT) cancel(id) // forget the paused/failed send
        _list.update { l -> l.filterNot { it.id == id && it.finished } }
        Notifs.cancel(app, Notifs.transferNotifId(id))
    }

    fun clearFinished() {
        _list.value.filter { it.finished && it.state != TState.PAUSED }.forEach { Notifs.cancel(app, Notifs.transferNotifId(it.id)) }
        _list.update { l -> l.filterNot { it.finished && it.state != TState.PAUSED } }
    }

    val anyActive: Boolean get() = synchronized(lockHolders) { lockHolders.isNotEmpty() }

    /** Wake + Wi-Fi locks while any transfer is running (Wi-Fi power-save throttles throughput badly). */
    private fun holdLocks(id: Int, acquire: Boolean) {
        synchronized(lockHolders) {
            val changed = if (acquire) lockHolders.add(id) else lockHolders.remove(id)
            if (!changed) return
            runCatching {
                if (lockHolders.isNotEmpty() && wakeLock == null) {
                    wakeLock = app.getSystemService(PowerManager::class.java)
                        .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "ferry:transfer").apply { acquire(6 * 60 * 60 * 1000L) }
                    val wm = app.getSystemService(WifiManager::class.java)
                    // LOW_LATENCY disables Wi-Fi power save while we are in the foreground (API 29+).
                    runCatching {
                        wifiLocks += wm.createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "ferry:lowlatency").apply {
                            setReferenceCounted(false); acquire()
                        }
                    }.onFailure { Log.w(TAG, "low-latency wifi lock failed", it) }
                    // HIGH_PERF still works in the background below API 34 (no-op on 34+). Also the fallback.
                    if (android.os.Build.VERSION.SDK_INT < 34 || wifiLocks.isEmpty()) runCatching {
                        @Suppress("DEPRECATION")
                        wifiLocks += wm.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "ferry:highperf").apply {
                            setReferenceCounted(false); acquire()
                        }
                    }
                } else if (lockHolders.isEmpty()) {
                    wakeLock?.let { if (it.isHeld) it.release() }; wakeLock = null
                    wifiLocks.forEach { l -> runCatching { if (l.isHeld) l.release() } }; wifiLocks.clear()
                }
            }.onFailure { Log.w(TAG, "locks", it) }
        }
        FerryService.syncLater(app)
    }
}

/**
 * Thread-safe throttled progress reporter (<= 4 UI updates / s) with a smoothed MB/s figure.
 * Several data connections may call [add] concurrently.
 */
class ProgressTracker(private val id: Int, initial: Long = 0) {
    private val done = AtomicLong(initial)
    private val lastEmit = AtomicLong(0)
    private val lock = Any()
    private var winStart = SystemClock.elapsedRealtime()
    private var winBytes = 0L
    @Volatile private var speed = 0.0

    val bytes get() = done.get()

    fun set(v: Long) { done.set(v) }

    fun add(n: Int) {
        done.addAndGet(n.toLong())
        val now = SystemClock.elapsedRealtime()
        synchronized(lock) {
            winBytes += n
            val dt = now - winStart
            if (dt >= 500) {
                val inst = winBytes * 1000.0 / dt
                speed = if (speed == 0.0) inst else speed * 0.5 + inst * 0.5
                winStart = now; winBytes = 0
            }
        }
        val last = lastEmit.get()
        if (now - last >= 250 && lastEmit.compareAndSet(last, now)) flush()
    }

    fun flush() {
        val d = done.get(); val s = speed
        Transfers.update(id) { if (it.finished) it else it.copy(done = d, speed = s) }
    }
}
