package app.ferry.android

import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.provider.MediaStore
import android.util.Log
import android.webkit.MimeTypeMap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.isActive
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.EOFException
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

private const val TAG = "FerryReceiver"

/** TCP listener that accepts offers / data connections and writes files into Download/Ferry via MediaStore. */
object Receiver {
    private lateinit var app: Context
    private val pool = Executors.newCachedThreadPool { r -> Thread(r, "ferry-rx").apply { isDaemon = true } }
    private val scope = CoroutineScope(SupervisorJob() + pool.asCoroutineDispatcher())
    private var server: ServerSocket? = null
    @Volatile var port = 0
        private set

    private const val MAX_CONNS = 64
    private val conns = AtomicInteger(0)

    /** v1.1 sessions by token, and by resume key (one live session per (senderId, transferId)). */
    private val sessions = ConcurrentHashMap<String, Session>()
    private val activeByKey = ConcurrentHashMap<String, Session>()
    /** resume key -> transfer row id, so a resumed transfer continues in the same row. */
    private val rowByKey = ConcurrentHashMap<String, Int>()
    private val stateLock = Any()

    fun init(ctx: Context) { app = ctx.applicationContext }

    @Synchronized
    fun start(): Int {
        server?.let { if (!it.isClosed) return port }
        fun open(p: Int) = ServerSocket().apply {
            reuseAddress = true
            receiveBufferSize = Proto.SOCK_BUF
            bind(InetSocketAddress(p), 50) // wildcard 0.0.0.0: reachable on Wi-Fi, hotspot and USB tethering
        }
        val ss = try { open(Proto.TCP_PORT) } catch (e: IOException) {
            Log.w(TAG, "port ${Proto.TCP_PORT} busy, using a free port"); open(0)
        }
        server = ss
        port = ss.localPort
        Log.i(TAG, "listening on $port")
        scope.launch { acceptLoop(ss) }
        scope.launch { runCatching { ResumeStore.expire() }.onFailure { Log.w(TAG, "expire", it) } }
        return port
    }

    @Synchronized
    fun stop() {
        runCatching { server?.close() }
        server = null
        port = 0
    }

    /** Never dies on an exception: only a closed server socket ends it. */
    private suspend fun acceptLoop(ss: ServerSocket) {
        while (!ss.isClosed) {
            val s = try { ss.accept() } catch (e: Throwable) {
                if (ss.isClosed) return
                Log.w(TAG, "accept failed", e)
                delay(200) // e.g. EMFILE: don't spin
                continue
            }
            if (conns.incrementAndGet() > MAX_CONNS) {
                conns.decrementAndGet()
                runCatching { s.close() }
                continue
            }
            try {
                scope.launch {
                    try { handle(s) } catch (e: Throwable) { Log.w(TAG, "connection failed", e) }
                    finally { conns.decrementAndGet(); runCatching { s.close() } }
                }
            } catch (e: Throwable) {
                conns.decrementAndGet(); runCatching { s.close() }
            }
        }
    }

    private suspend fun handle(s: Socket) {
        s.tcpNoDelay = true
        s.soTimeout = 20_000
        s.keepAlive = true
        val inp = DataInputStream(BufferedInputStream(s.getInputStream(), 256 * 1024))
        val out = BufferedOutputStream(s.getOutputStream(), 8192)

        val magic = ByteArray(4)
        inp.readFully(magic)
        val ver = inp.readUnsignedByte()
        if (!magic.contentEquals(Proto.MAGIC) || ver != Proto.VERSION) {
            runCatching { Proto.writeFrame(out, Proto.response(false, "version")) }
            return
        }
        val first = Proto.readFrame(inp)
        when (first.optString("type")) {
            "join" -> { handleJoin(s, inp, first); return }
            "offer" -> {}
            else -> { runCatching { Proto.writeFrame(out, Proto.response(false, "error")) }; return }
        }
        val offer = try { Offer.fromJson(first) } catch (e: Exception) {
            Log.w(TAG, "bad offer: ${e.message}")
            runCatching { Proto.writeFrame(out, Proto.response(false, "error")) }
            return
        }
        val ip = s.inetAddress.hostAddress ?: "?"
        Log.i(TAG, "offer from ${offer.senderName} ($ip): ${offer.files.size} files, ${offer.totalSize} bytes, " +
            "text=${offer.text != null} caps=${offer.caps} tid=${offer.transferId}")

        if (offer.files.isNotEmpty() && offer.multistream && v11Allowed(offer)) {
            handleV11(s, inp, out, offer, ip)
            return
        }

        val accepted = decide(s, inp, offer, ip, autoAccept = false)
        if (accepted != true) {
            runCatching { Proto.writeFrame(out, Proto.response(false, if (accepted == null) "timeout" else "declined")) }
            return
        }
        Proto.writeFrame(out, Proto.response(true))

        if (offer.files.isEmpty()) {
            val text = offer.text ?: ""
            copyToClipboard(text)
            Proto.writeFrame(out, Proto.done(true))
            val id = Transfers.create {
                Transfer(it, Dir.IN, offer.senderId, offer.senderName, text.take(80), 0, 0, state = TState.ACTIVE, text = text)
            }
            Transfers.finish(id, TState.DONE)
            return
        }
        receiveV1(s, inp, out, offer)
    }

    private fun v11Allowed(o: Offer): Boolean {
        if (o.chunkSize !in Proto.MIN_CHUNK..Proto.MAX_CHUNK) return false
        var total = 0L
        for (f in o.files) total += Proto.chunkCount(f.size, o.chunkSize)
        return total <= Proto.MAX_TOTAL_CHUNKS
    }

    /** true = accepted, false = declined, null = timed out / sender gave up. */
    private suspend fun decide(s: Socket, inp: DataInputStream, offer: Offer, ip: String, autoAccept: Boolean): Boolean? {
        if (autoAccept || (offer.senderId.isNotBlank() && Prefs.isTrusted(offer.senderId)) || (BuildConfig.DEBUG && Offers.debugAutoAcceptAll)) {
            Sounds.incoming() // auto-accepted (trusted / resumed): still announce it
            return true
        }
        // The sender sends nothing while it waits; EOF here means it gave up -> withdraw the popup.
        var key = -1
        val watcher = scope.launch {
            try {
                s.soTimeout = 200
                while (isActive) {
                    val r = try { inp.read() } catch (e: SocketTimeoutException) { continue }
                    if (r < 0) break
                }
            } catch (_: Exception) {}
            if (isActive && key >= 0) { Log.i(TAG, "sender disconnected while asking; withdrawing offer"); Offers.withdraw(key) }
        }
        try {
            return Offers.ask(app, offer, ip) { key = it }
        } finally {
            watcher.cancelAndJoin() // never read concurrently with the data that follows
            runCatching { s.soTimeout = 20_000 }
        }
    }

    private fun titleFor(offer: Offer): String =
        if (offer.files.size == 1) Proto.sanitize(offer.files[0].name).last()
        else {
            val tops = offer.files.map { Proto.sanitize(it.name) }.filter { it.size > 1 }.map { it[0] }.toSet()
            if (tops.size == 1 && offer.files.all { Proto.sanitize(it.name).size > 1 }) "Folder “${tops.first()}”"
            else Fmt.count(offer.files.size, "file")
        }

    // ============================================================== v1 (sequential)

    private fun receiveV1(s: Socket, inp: DataInputStream, out: BufferedOutputStream, offer: Offer) {
        val now = SystemClock.elapsedRealtime()
        val id = Transfers.create {
            Transfer(it, Dir.IN, offer.senderId, offer.senderName, titleFor(offer), offer.files.size, offer.totalSize,
                state = TState.ACTIVE, dataStartedAt = now)
        }
        Transfers.attach(id, s)
        s.soTimeout = 60_000
        val resolver = app.contentResolver
        val tracker = ProgressTracker(id)
        val buf = ByteArray(Proto.BUF)
        val saved = mutableListOf<Uri>()
        val mimes = mutableListOf<String?>()
        val names = mutableListOf<String>()
        val folders = HashMap<String, String>()
        var current: Uri? = null
        try {
            for (f in offer.files) {
                val (rel, fileName) = placement(f.name, folders)
                val mime = mimeFor(fileName)
                // Pending (hidden, ".pending-" on disk) until fully written: never visible under its final name early.
                val uri = insertPending(rel, fileName, mime)
                current = uri
                resolver.openFileDescriptor(uri, "w")!!.use { pfd ->
                    FileOutputStream(pfd.fileDescriptor).use { fos ->
                        Proto.copyExact(inp, fos, f.size, buf) { tracker.add(it) }
                        fos.flush()
                        runCatching { pfd.fileDescriptor.sync() }
                    }
                }
                publish(uri)
                current = null
                saved += uri; mimes += mime
                names += relName(rel, displayName(uri) ?: fileName)
                Log.i(TAG, "saved ${rel}${displayName(uri) ?: fileName} (${f.size} bytes)")
            }
            tracker.flush()
            Proto.writeFrame(out, Proto.done(true))
            Transfers.update(id) { it.copy(mimes = mimes, names = names) }
            Transfers.finish(id, TState.DONE, uris = saved)
            val t = Transfers.get(id)
            if (t != null) Log.i(TAG, "RECEIVED ${offer.totalSize} bytes in ${t.finishedAt - t.dataStartedAt} ms = ${Fmt.speed(t.avgSpeed)}")
        } catch (e: Exception) {
            Log.w(TAG, "receive failed", e)
            current?.let { u -> runCatching { resolver.delete(u, null, null) } }
            if (!Transfers.isCancelled(id)) {
                runCatching { Proto.writeFrame(out, Proto.done(false, e.message ?: "receive failed")) }
                Transfers.finish(id, TState.FAILED, if (e is EOFException) "Sender stopped the transfer" else (e.message ?: "Receive failed"))
            }
        }
    }

    // ============================================================== v1.1 (resume + multistream)

    private class Session(
        val token: String,
        val offer: Offer,
        val state: RxState,
        val control: Socket,
        val rowId: Int,
        val tracker: ProgressTracker,
    ) {
        val lock = Any() // serializes RxState updates
        val fileLocks = Array(state.files.size) { Any() }
        val streams = arrayOfNulls<FileOutputStream>(state.files.size)
        val data: MutableSet<Socket> = ConcurrentHashMap.newKeySet()
        val activeData = AtomicInteger(0)
        val dataIdle = Object()
        @Volatile var closed = false
        @Volatile var discard = false
        @Volatile var lastActivity = SystemClock.elapsedRealtime()
        var lastSave = 0L
        val saving = java.util.concurrent.atomic.AtomicBoolean(false)
        val ended = java.util.concurrent.CountDownLatch(1)

        fun abort() {
            closed = true
            runCatching { control.close() }
            data.forEach { runCatching { it.close() } }
        }
    }

    private suspend fun handleV11(s: Socket, inp: DataInputStream, out: BufferedOutputStream, offer: Offer, ip: String) {
        val tid = offer.transferId!!
        val key = ResumeStore.key(offer.senderId, tid)

        // A reconnecting sender supersedes a stale session of the same transfer.
        activeByKey[key]?.let { old ->
            Log.i(TAG, "superseding stale session ${old.token}")
            old.abort()
            runCatching { old.ended.await(5, java.util.concurrent.TimeUnit.SECONDS) }
        }

        var state = synchronized(stateLock) { ResumeStore.load(offer.senderId, tid) }
        if (state != null && !state.matches(offer)) {
            Log.w(TAG, "stored state does not match offer; discarding")
            ResumeStore.discard(state); state = null
        }
        val resuming = state?.accepted == true
        if (resuming) Log.i(TAG, "resuming $tid: ${state!!.doneBytes()} of ${offer.totalSize} bytes already here; auto-accepting")
        val accepted = decide(s, inp, offer, ip, autoAccept = resuming)
        if (accepted != true) {
            if (accepted == false && state != null) synchronized(stateLock) { ResumeStore.discard(state) } // explicit decline
            runCatching { Proto.writeFrame(out, Proto.response(false, if (accepted == null) "timeout" else "declined")) }
            return
        }
        val st = state ?: RxState(
            offer.senderId, tid, offer.chunkSize,
            offer.files.map { RxFile(it.name, it.size, Proto.chunkCount(it.size, offer.chunkSize).toInt()) },
        )
        st.accepted = true
        ResumeStore.save(st)

        val have = JSONArray()
        st.files.forEachIndexed { i, f ->
            if (!f.done.isEmpty) have.put(JSONObject().put("index", i).put("ranges", Proto.toRanges(f.done)))
        }
        val token = Proto.randomToken()
        val resp = Proto.response(true).apply {
            put("caps", JSONArray(Proto.CAPS)); put("session", token); put("streams", Proto.RECV_STREAMS)
            put("have", have)
        }
        if (runCatching { Proto.encodeFrame(resp) }.isFailure) resp.put("have", JSONArray()) // too big: resend all

        val already = st.doneBytes()
        val now = SystemClock.elapsedRealtime()
        val rowId = rowByKey[key]?.takeIf { rid -> Transfers.get(rid)?.let { it.state != TState.DONE && it.state != TState.CANCELLED } == true }
            ?.also { rid ->
                Transfers.update(rid) {
                    it.copy(state = TState.ACTIVE, done = already, resumedFrom = already, dataStartedAt = now, finishedAt = 0,
                        message = null, note = "Resuming…")
                }
            }
            ?: Transfers.create {
                Transfer(it, Dir.IN, offer.senderId, offer.senderName, titleFor(offer), offer.files.size, offer.totalSize,
                    done = already, resumedFrom = already, state = TState.ACTIVE, dataStartedAt = now,
                    note = if (resuming) "Resuming…" else null)
            }
        rowByKey[key] = rowId
        val session = Session(token, offer, st, s, rowId, ProgressTracker(rowId, already))
        Transfers.attach(rowId, s)
        Transfers.setOnCancel(rowId) { scope.launch { discardTransfer(key, offer.senderId, tid) } }
        sessions[token] = session
        activeByKey[key] = session
        Log.i(TAG, "v1.1 session $token: streams=${Proto.RECV_STREAMS} have=${resp.optJSONArray("have").toString().take(400)}")

        try {
            Proto.writeFrame(out, resp)
            s.soTimeout = 15_000
            while (true) {
                val fr = try { Proto.readFrame(inp) } catch (e: SocketTimeoutException) {
                    if (session.closed) throw IOException("closed")
                    val idle = SystemClock.elapsedRealtime() - session.lastActivity
                    if (session.activeData.get() == 0 && idle > 120_000) throw IOException("sender idle")
                    continue
                }
                if (fr.optString("type") == "complete") {
                    finalizeSession(session, out)
                    break
                }
            }
        } catch (e: Exception) {
            if (!session.closed) Log.w(TAG, "control connection ended ($e); keeping partial data for resume")
            val cancelled = Transfers.isCancelled(rowId)
            if (!cancelled && Transfers.get(rowId)?.finished == false) {
                session.tracker.flush()
                Transfers.update(rowId) {
                    it.copy(state = TState.PAUSED, finishedAt = SystemClock.elapsedRealtime(), speed = 0.0, note = null,
                        message = "Interrupted · resumes when ${offer.senderName} sends again")
                }
            }
        } finally {
            session.abort()
            sessions.remove(token)
            // wait for data handlers to stop writing before closing the files
            synchronized(session.dataIdle) {
                val until = SystemClock.elapsedRealtime() + 5000
                while (session.activeData.get() > 0 && SystemClock.elapsedRealtime() < until) session.dataIdle.wait(200)
            }
            closeFiles(session)
            synchronized(stateLock) {
                activeByKey.remove(key, session)
                when {
                    session.discard || Transfers.isCancelled(rowId) -> ResumeStore.discard(st)
                    Transfers.get(rowId)?.state == TState.DONE -> ResumeStore.remove(key)
                    else -> synchronized(session.lock) { ResumeStore.save(st) }
                }
            }
            session.ended.countDown()
        }
    }

    /** Explicit cancel / discard on the receiver: drop partial data + state. */
    private fun discardTransfer(key: String, senderId: String, tid: String) {
        synchronized(stateLock) {
            val live = activeByKey[key]
            if (live != null) { live.discard = true; live.abort(); return }
            ResumeStore.load(senderId, tid)?.let { ResumeStore.discard(it) }
        }
        rowByKey.remove(key)
    }

    private fun handleJoin(s: Socket, inp: DataInputStream, join: JSONObject) {
        val session = sessions[join.optString("session")] ?: return
        if (session.closed || session.data.size >= Proto.RECV_STREAMS + 4) return
        val st = session.state
        session.data.add(s)
        session.activeData.incrementAndGet()
        Transfers.attach(session.rowId, s)
        if (session.closed) runCatching { s.close() }
        val buf = ByteArray(Proto.BUF)
        var chunks = 0
        try {
            s.soTimeout = 60_000
            runCatching { s.receiveBufferSize = Proto.SOCK_BUF }
            while (true) {
                val fr = Proto.readFrame(inp)
                when (fr.optString("type")) {
                    "chunk" -> {
                        val idx = fr.optLong("index", -1)
                        val ch = fr.optLong("chunk", -1)
                        val len = fr.optLong("length", -1)
                        if (idx < 0 || idx >= st.files.size) throw IOException("bad file index $idx")
                        val f = st.files[idx.toInt()]
                        if (ch < 0 || ch >= f.chunks) throw IOException("bad chunk $ch for file $idx")
                        val expect = Proto.chunkLen(f.size, st.chunkSize, ch)
                        if (len != expect) throw IOException("bad chunk length $len (expected $expect)")
                        val channel = openFile(session, idx.toInt())
                        var pos = ch * st.chunkSize
                        var left = len
                        while (left > 0) {
                            val r = inp.read(buf, 0, minOf(buf.size.toLong(), left).toInt())
                            if (r < 0) throw EOFException("data connection ended mid-chunk")
                            val bb = ByteBuffer.wrap(buf, 0, r)
                            while (bb.hasRemaining()) pos += channel.write(bb, pos)
                            left -= r
                            session.tracker.add(r)
                            session.lastActivity = SystemClock.elapsedRealtime()
                        }
                        chunkDone(session, idx.toInt(), ch.toInt())
                        chunks++
                    }
                    "end" -> break
                    else -> throw IOException("unexpected frame ${fr.optString("type")}")
                }
            }
        } catch (e: Exception) {
            if (!session.closed) Log.w(TAG, "data connection failed after $chunks chunks: ${e.message}")
        } finally {
            session.data.remove(s)
            Transfers.detach(session.rowId, s)
            runCatching { s.close() }
            session.activeData.decrementAndGet()
            synchronized(session.dataIdle) { session.dataIdle.notifyAll() }
        }
    }

    /** Marks a chunk done (after its bytes were written); persists about every 2 s, after syncing the data. */
    private fun chunkDone(session: Session, idx: Int, ch: Int) {
        val snapshot = synchronized(session.lock) {
            session.state.files[idx].done.set(ch)
            val now = SystemClock.elapsedRealtime()
            if (now - session.lastSave > 2000 && session.saving.compareAndSet(false, true)) {
                session.lastSave = now
                session.state.updatedAt = System.currentTimeMillis()
                session.state.toJson().toString()
            } else null
        } ?: return
        try {
            // everything in the snapshot was written before it was taken: sync, then record it
            for (i in session.streams.indices) session.streams[i]?.let { s -> runCatching { s.channel.force(false) } }
            ResumeStore.saveJson(session.state.key, snapshot)
        } finally { session.saving.set(false) }
    }

    /** Opens (creating if needed) the pending MediaStore item of file [idx] for positional writes. */
    private fun openFile(session: Session, idx: Int): FileChannel {
        synchronized(session.fileLocks[idx]) {
            session.streams[idx]?.let { return it.channel }
            if (session.closed) throw IOException("session closed")
            val f = session.state.files[idx]
            var pfd: ParcelFileDescriptor? = null
            f.uri?.let { u ->
                pfd = runCatching { app.contentResolver.openFileDescriptor(Uri.parse(u), "rw") }.getOrNull()
                if (pfd == null) {
                    Log.w(TAG, "pending item for ${f.name} is gone; restarting that file")
                    synchronized(session.lock) { f.done.clear(); f.uri = null }
                }
            }
            if (pfd == null) {
                val (rel, name) = synchronized(session.lock) { placement(f.name, session.state.folders) }
                val uri = insertPending(rel, name, mimeFor(name))
                synchronized(session.lock) {
                    f.uri = uri.toString(); f.rel = rel; f.display = name
                    ResumeStore.save(session.state) // track the pending item right away
                }
                pfd = app.contentResolver.openFileDescriptor(uri, "rw") ?: throw IOException("Can't open ${f.name}")
            }
            val fos = ParcelFileDescriptor.AutoCloseOutputStream(pfd)
            session.streams[idx] = fos
            return fos.channel
        }
    }

    private fun closeFiles(session: Session) {
        for (i in session.streams.indices) synchronized(session.fileLocks[i]) {
            session.streams[i]?.let { runCatching { it.channel.force(false) }; runCatching { it.close() } }
            session.streams[i] = null
        }
    }

    private fun finalizeSession(session: Session, out: BufferedOutputStream) {
        val st = session.state
        // The sender sends "complete" after its data connections ended; let ours drain.
        synchronized(session.dataIdle) {
            val until = SystemClock.elapsedRealtime() + 60_000
            while (session.activeData.get() > 0 && SystemClock.elapsedRealtime() < until) session.dataIdle.wait(200)
        }
        val missing = synchronized(session.lock) { st.files.count { !it.complete } }
        if (missing > 0) {
            Log.w(TAG, "complete but $missing files have missing chunks")
            synchronized(session.lock) { ResumeStore.save(st) }
            runCatching { Proto.writeFrame(out, Proto.done(false, "incomplete")) }
            session.tracker.flush()
            Transfers.update(session.rowId) {
                it.copy(state = TState.PAUSED, finishedAt = SystemClock.elapsedRealtime(), speed = 0.0, note = null,
                    message = "Incomplete · resumes when ${session.offer.senderName} sends again")
            }
            return
        }
        val uris = mutableListOf<Uri>()
        val mimes = mutableListOf<String?>()
        val names = mutableListOf<String>()
        try {
            for (i in st.files.indices) {
                val f = st.files[i]
                val ch = openFile(session, i) // creates 0-byte files too
                ch.truncate(f.size)
                ch.force(false) // flushed before DONE (once per file, never per chunk)
                synchronized(session.fileLocks[i]) { session.streams[i]?.close(); session.streams[i] = null }
            }
            for (f in st.files) {
                val uri = Uri.parse(f.uri!!)
                publish(uri)
                val disp = displayName(uri) ?: f.display
                uris += uri; mimes += mimeFor(disp); names += relName(f.rel, disp)
                Log.i(TAG, "saved ${f.rel}$disp (${f.size} bytes)")
            }
        } catch (e: Exception) {
            Log.w(TAG, "finalize failed", e)
            runCatching { Proto.writeFrame(out, Proto.done(false, e.message ?: "could not save files")) }
            Transfers.finish(session.rowId, TState.FAILED, e.message ?: "Could not save files")
            return
        }
        session.tracker.flush()
        Proto.writeFrame(out, Proto.done(true))
        Transfers.update(session.rowId) { it.copy(mimes = mimes, names = names, note = null, done = it.total) }
        Transfers.finish(session.rowId, TState.DONE, uris = uris)
        rowByKey.remove(ResumeStore.key(st.senderId, st.transferId))
        val t = Transfers.get(session.rowId)
        if (t != null) Log.i(TAG, "RECEIVED v1.1 ${session.offer.totalSize} bytes (${t.done - t.resumedFrom} this session) in ${t.finishedAt - t.dataStartedAt} ms = ${Fmt.speed(t.avgSpeed)}")
    }

    // ============================================================== storage helpers

    /** Sanitized (relative folder under Download/Ferry/, file name), resolving top-level folder collisions once. */
    private fun placement(offered: String, folders: MutableMap<String, String>): Pair<String, String> {
        val comps = Proto.sanitize(offered).toMutableList()
        if (comps.size > 1) comps[0] = folders.getOrPut(comps[0]) { resolveFolder(comps[0]) }
        return comps.dropLast(1).joinToString("") { "$it/" } to comps.last()
    }

    private fun relName(rel: String, name: String) = rel + name

    private fun insertPending(rel: String, fileName: String, mime: String): Uri =
        app.contentResolver.insert(collection(), ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
            put(MediaStore.MediaColumns.MIME_TYPE, mime)
            put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/Ferry/" + rel)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }) ?: throw IOException("Could not create $fileName in Downloads")

    private fun publish(uri: Uri) {
        val n = app.contentResolver.update(uri, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null)
        if (n < 1) throw IOException("Could not publish ${displayName(uri) ?: uri}")
    }

    private fun collection(): Uri = MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)

    private fun displayName(uri: Uri): String? = runCatching {
        app.contentResolver.query(uri, arrayOf(MediaStore.MediaColumns.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) it.getString(0) else null
        }
    }.getOrNull()

    /** MIME derived from the extension so MediaStore never rewrites the file name's extension. */
    fun mimeFor(fileName: String): String {
        val ext = fileName.substringAfterLast('.', "").lowercase(Locale.ROOT)
        if (ext.isEmpty()) return "application/octet-stream"
        if (ext == "apk") return APK_MIME
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "application/octet-stream"
    }

    /** Top-level folder collision handling: "Photos" -> "Photos (1)" once per transfer. */
    private fun resolveFolder(top: String): String {
        var cand = top
        var n = 0
        while (folderExists(cand)) { n++; cand = "$top ($n)" }
        return cand
    }

    private fun folderExists(name: String): Boolean {
        @Suppress("DEPRECATION")
        val f = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), "Ferry/$name")
        if (runCatching { f.exists() }.getOrDefault(false)) return true
        val like = (Environment.DIRECTORY_DOWNLOADS + "/Ferry/" + name + "/")
            .replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_") + "%"
        return runCatching {
            val args = android.os.Bundle().apply {
                putString(android.content.ContentResolver.QUERY_ARG_SQL_SELECTION, "${MediaStore.MediaColumns.RELATIVE_PATH} LIKE ? ESCAPE '\\'")
                putStringArray(android.content.ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, arrayOf(like))
                // include our own pending items (partial transfers) so two transfers never share a folder
                putInt(MediaStore.QUERY_ARG_MATCH_PENDING, MediaStore.MATCH_INCLUDE)
            }
            app.contentResolver.query(collection(), arrayOf(MediaStore.MediaColumns._ID), args, null)?.use { it.count > 0 } ?: false
        }.getOrDefault(false)
    }

    private fun copyToClipboard(text: String) {
        Handler(Looper.getMainLooper()).post {
            runCatching {
                app.getSystemService(ClipboardManager::class.java)
                    .setPrimaryClip(ClipData.newPlainText("Ferry", text))
            }
        }
    }

    fun copyText(ctx: Context, text: String) {
        runCatching {
            ctx.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("Ferry", text))
        }
    }
}
