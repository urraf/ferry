package app.ferry.android

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.system.Os
import android.system.OsConstants
import android.util.Log
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.Closeable
import java.io.DataInputStream
import java.io.EOFException
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.io.InputStream
import java.net.ConnectException
import java.net.InetSocketAddress
import java.net.NoRouteToHostException
import java.net.Socket
import java.net.SocketTimeoutException
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.util.BitSet
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

private const val TAG = "FerrySender"

/** Something the user chose to send. */
sealed class SendSource {
    data class Content(val uri: Uri) : SendSource()
    /** A local file we can read directly (e.g. an installed app's APK); [name] may contain '/'. */
    data class LocalFile(val path: String, val name: String) : SendSource()
}

/** Outgoing transfers: v1 sequential or v1.1 resume + multistream, with auto-reconnect (PROTOCOL.md). */
object Sender {
    private val pool = Executors.newCachedThreadPool { r -> Thread(r, "ferry-tx").apply { isDaemon = true } }
    private val dispatcher = pool.asCoroutineDispatcher()
    private val scope = CoroutineScope(SupervisorJob() + dispatcher)
    private lateinit var app: Context

    private const val RETRY_EVERY_MS = 3_000L
    private const val RETRY_FOR_MS = 120_000L
    /** Sources kept open for the whole job (share-sheet grants can be revoked once the sheet closes). */
    private const val PREOPEN_MAX = 512

    private class Item(
        val name: String, val size: Long, val mtime: Long, val mime: String?,
        val src: SendSource, val spool: File? = null,
    ) {
        val entry get() = FileEntry(name, size, mime, mtime)
    }

    /** An open source file. Seekable ones are shared by all data connections (positional reads). */
    private class Handle(val pfd: ParcelFileDescriptor?, val channel: FileChannel?, val seekable: Boolean) : Closeable {
        override fun close() { runCatching { channel?.close() }; runCatching { pfd?.close() } }
    }

    private class Job(
        val id: Int,
        var peer: Peer,
        val sources: List<SendSource>,
        val text: String?,
    ) {
        var items: List<Item>? = null
        val handles = ConcurrentHashMap<Int, Handle>()
        @Volatile var peerIsV11 = false
        @Volatile var running = false
        /** A v1 (non-resumable) peer already received part of the data in this attempt. */
        @Volatile var v1DataStarted = false
        /** Auto-reconnect only applies once an attempt actually reached the peer. */
        @Volatile var everConnected = false
        @Volatile var reconnecting = false
        var persistKey: String? = null
    }

    private val jobs = ConcurrentHashMap<Int, Job>()
    private val _activeCount = MutableStateFlow(0)
    val activeCount: StateFlow<Int> = _activeCount

    fun init(ctx: Context) {
        app = ctx.applicationContext
        scope.launch { runCatching { restorePersisted() }.onFailure { Log.w(TAG, "restore", it) } }
    }

    // ------------------------------------------------------------------ public API

    fun sendUris(ctx: Context, peer: Peer, uris: List<Uri>): Int = send(ctx, peer, uris.map { SendSource.Content(it) })

    /** A peer added by IP shows its real name when discovery knows that address. */
    private fun named(p: Peer): Peer = if (!p.manual) p else
        Discovery.peers.value.firstOrNull { !it.manual && it.host == p.host && it.port == p.port }?.let { p.copy(name = it.name, platform = it.platform) } ?: p

    fun send(ctx: Context, peer0: Peer, sources: List<SendSource>): Int {
        val peer = named(peer0)
        val id = Transfers.create {
            Transfer(it, Dir.OUT, peer.id, peer.name, Fmt.count(sources.size, "file"), sources.size, 0, state = TState.CONNECTING)
        }
        val job = Job(id, peer, sources, null)
        jobs[id] = job
        launch(job, fresh = true)
        return id
    }

    fun sendText(ctx: Context, peer0: Peer, text: String): Int {
        val peer = named(peer0)
        val id = Transfers.create {
            Transfer(it, Dir.OUT, peer.id, peer.name, text.take(80), 0, 0, state = TState.CONNECTING, text = text)
        }
        val job = Job(id, peer, emptyList(), text)
        jobs[id] = job
        launch(job, fresh = true)
        return id
    }

    fun canResume(id: Int) = jobs[id]?.let { !it.running && it.text == null } ?: false

    /** Resume a paused send (user tapped Resume). */
    fun resume(ctx: Context, id: Int) {
        val job = jobs[id] ?: return
        if (job.running) return
        job.reconnecting = false
        Transfers.update(id) { it.copy(state = TState.CONNECTING, message = null, note = null, finishedAt = 0) }
        launch(job, fresh = false)
    }

    // ------------------------------------------------------------------ job driver

    private fun launch(job: Job, fresh: Boolean) {
        job.running = true
        _activeCount.value = jobs.values.count { it.running }
        Discovery.acquire("send-${job.id}") // to re-find the peer by id if its IP changes
        Transfers.setOnCancel(job.id) { forget(job) }
        val j = scope.launch {
            try {
                run(job)
            } catch (e: CancellationException) {
                // user cancel
            } catch (e: Throwable) {
                Log.w(TAG, "send job crashed", e)
                if (!Transfers.isCancelled(job.id)) Transfers.finish(job.id, TState.FAILED, e.message ?: "Send failed")
            } finally {
                job.running = false
                Discovery.release("send-${job.id}")
                val t = Transfers.get(job.id)
                // PAUSED keeps its open handles: share-sheet grants may be gone by the time the user taps Resume
                // FAILED jobs stay resumable too (Resume re-offers; the receiver answers with what it has)
                if (t == null || (t.state != TState.PAUSED && !(t.state == TState.FAILED && job.text == null && job.items != null))) forget(job)
                _activeCount.value = jobs.values.count { it.running }
                FerryService.syncLater(app)
            }
        }
        Transfers.attachJob(job.id, j)
    }

    private fun forget(job: Job) {
        jobs.remove(job.id)
        closeHandles(job)
        job.items?.forEach { it.spool?.delete() }
        job.persistKey?.let { SendStore.remove(it) }
    }

    private fun closeHandles(job: Job) {
        job.handles.values.forEach { it.close() }
        job.handles.clear()
    }

    private sealed class Outcome {
        object Done : Outcome()
        object Stop : Outcome() // already finished (declined/refused/failed with a final message)
        class Retry(val e: Exception) : Outcome()
    }

    private suspend fun run(job: Job) {
        if (job.text == null && job.items == null) {
            val items = job.sources.map { resolve(it) }
            job.items = items
            val total = items.fold(0L) { a, b -> Math.addExact(a, b.size) }
            val title = titleFor(items)
            Transfers.update(job.id) { it.copy(title = title, total = total, fileCount = items.size) }
            job.persistKey = SendStore.save(job.peer, items.map { SendStore.Item(it.name, it.size, it.mtime, it.mime, it.src) }, title)
            // keep sources open for the job's lifetime when we can
            if (items.size <= PREOPEN_MAX) items.forEachIndexed { i, it -> runCatching { job.handles[i] = open(it) } }
        }
        var deadline = 0L
        while (true) {
            val out = try {
                attempt(job)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (Transfers.isCancelled(job.id)) return
                Outcome.Retry(e)
            }
            when (out) {
                Outcome.Done, Outcome.Stop -> { job.reconnecting = false; return }
                is Outcome.Retry -> {
                    if (Transfers.isCancelled(job.id)) return
                    val e = out.e
                    Log.w(TAG, "attempt failed: $e")
                    if (!isNetworkError(e) || job.text != null || job.v1DataStarted || !job.everConnected) { fail(job, e); return }
                    job.reconnecting = true
                    val now = SystemClock.elapsedRealtime()
                    if (deadline == 0L) deadline = now + RETRY_FOR_MS
                    if (now >= deadline) {
                        Transfers.update(job.id) {
                            it.copy(state = TState.PAUSED, finishedAt = SystemClock.elapsedRealtime(), speed = 0.0, note = null,
                                message = "couldn't reach ${job.peer.name}")
                        }
                        return
                    }
                    Transfers.update(job.id) { it.copy(state = TState.RECONNECTING, speed = 0.0, note = "Reconnecting…") }
                    delay(RETRY_EVERY_MS)
                    // its IP may have changed: look it up again by id
                    Discovery.find(job.peer.id)?.let { p ->
                        if (p.host != job.peer.host || p.port != job.peer.port) Log.i(TAG, "peer moved to ${p.host}:${p.port}")
                        job.peer = p
                    }
                }
            }
        }
    }

    private fun isNetworkError(e: Exception): Boolean =
        e is IOException && e !is FrameTooLarge && e !is SourceError && e !is ProtocolRefused

    private class SourceError(msg: String, cause: Throwable? = null) : IOException(msg, cause)
    private class ProtocolRefused(msg: String) : IOException(msg)

    private fun fail(job: Job, e: Exception) {
        if (Transfers.isCancelled(job.id)) return
        Log.w(TAG, "send failed", e)
        val peer = job.peer
        val msg = when (e) {
            is SourceError, is FrameTooLarge, is ProtocolRefused -> e.message ?: "Send failed"
            is ConnectException, is NoRouteToHostException -> "Couldn't reach ${peer.name}. Is Ferry open on it?"
            is SocketTimeoutException -> "${peer.name} stopped responding"
            is EOFException, is java.net.SocketException -> "Connection to ${peer.name} was lost"
            else -> e.message ?: "Send failed"
        }
        Transfers.finish(job.id, TState.FAILED, msg)
    }

    /** One connection attempt (offer → response → data → done). */
    private fun attempt(job: Job): Outcome {
        val id = job.id
        val peer = job.peer
        val items = job.items.orEmpty()
        val total = items.sumOf { it.size }
        val offer = if (job.text != null) {
            Offer(Prefs.deviceId, Prefs.name.value, "android", emptyList(), 0, job.text)
        } else {
            val entries = items.map { it.entry }
            Offer(Prefs.deviceId, Prefs.name.value, "android", entries, total, null,
                caps = Proto.CAPS, transferId = Proto.transferId(Prefs.deviceId, entries), chunkSize = Proto.CHUNK_SIZE)
        }
        val offerJson = offer.toFittingJson() // throws a clear error if > 1 MiB even without mime fields
        job.v1DataStarted = false

        val s = Socket()
        Transfers.attach(id, s)
        try {
            if (Transfers.isCancelled(id)) throw CancellationException()
            s.sendBufferSize = Proto.SOCK_BUF
            s.receiveBufferSize = Proto.SOCK_BUF
            s.tcpNoDelay = true
            s.keepAlive = true
            // Plain socket (never bound to the "default network"): the kernel's subnet route picks Wi-Fi,
            // a no-internet Wi-Fi, or our hotspot interface for LAN peers.
            s.connect(InetSocketAddress(peer.host, peer.port), 6000)
            job.everConnected = true
            val out = BufferedOutputStream(s.getOutputStream(), 64 * 1024)
            val inp = DataInputStream(BufferedInputStream(s.getInputStream(), 64 * 1024))
            out.write(Proto.MAGIC)
            out.write(Proto.VERSION)
            Proto.writeFrame(out, offerJson)
            Transfers.update(id) { it.copy(state = TState.WAITING, note = null) }

            s.soTimeout = (Proto.DECISION_TIMEOUT_MS + 15_000).toInt()
            val resp = Proto.readFrame(inp)
            if (!resp.optBoolean("accepted", false)) {
                if (resp.optString("reason") == "busy" && job.reconnecting) throw IOException("${peer.name} is busy (stale session)")
                when (val reason = resp.optString("reason", "declined")) {
                    "declined" -> Transfers.finish(id, TState.DECLINED, "Declined")
                    "timeout" -> Transfers.finish(id, TState.DECLINED, "No response")
                    "busy" -> Transfers.finish(id, TState.FAILED, "${peer.name} is busy")
                    "version" -> Transfers.finish(id, TState.FAILED, "${peer.name} needs a newer Ferry")
                    else -> Transfers.finish(id, TState.FAILED, "Refused ($reason)")
                }
                return Outcome.Stop
            }
            val caps = resp.optJSONArray("caps")
            val v11 = offer.multistream && caps != null && (0 until caps.length()).any { caps.optString(it) == "multistream" } &&
                resp.optString("session").isNotEmpty()
            job.peerIsV11 = v11
            val start = SystemClock.elapsedRealtime()

            if (job.text != null || items.isEmpty()) {
                Transfers.update(id) { it.copy(state = TState.ACTIVE, dataStartedAt = start) }
                s.soTimeout = 60_000
                return readDone(job, inp, offer)
            }

            if (!v11) {
                // ---- v1: sequential stream of every file
                Transfers.update(id) { it.copy(state = TState.ACTIVE, dataStartedAt = start, done = 0, resumedFrom = 0) }
                s.soTimeout = 60_000
                val tracker = ProgressTracker(id)
                val buf = ByteArray(Proto.BUF)
                job.v1DataStarted = true
                items.forEachIndexed { i, item ->
                    openStream(job, i, item).use { stream ->
                        Proto.copyExact(stream, out, item.size, buf) { n -> tracker.add(n) }
                    }
                }
                out.flush()
                tracker.flush()
                s.soTimeout = 180_000
                return readDone(job, inp, offer)
            }

            // ---- v1.1: shared chunk queue over parallel data connections
            val chunkSize = Proto.CHUNK_SIZE
            val have = Array(items.size) { BitSet() }
            resp.optJSONArray("have")?.let { arr ->
                for (k in 0 until arr.length()) {
                    val o = arr.optJSONObject(k) ?: continue
                    val idx = o.optInt("index", -1)
                    if (idx !in items.indices) continue
                    have[idx] = Proto.fromRanges(o.optJSONArray("ranges"), Proto.chunkCount(items[idx].size, chunkSize))
                }
            }
            val tasks = ConcurrentLinkedQueue<Task>()
            var haveBytes = 0L
            var haveChunks = 0
            items.forEachIndexed { i, item ->
                val n = Proto.chunkCount(item.size, chunkSize)
                val missing = (0 until n).filter { !have[i].get(it.toInt()) }
                haveChunks += (n - missing.size).toInt()
                haveBytes += (0 until n).filter { have[i].get(it.toInt()) }.sumOf { Proto.chunkLen(item.size, chunkSize, it) }
                if (missing.isEmpty()) return@forEachIndexed
                if (job.handles[i] == null && job.handles.size < 1024) runCatching { job.handles[i] = open(item) }
                val seekable = job.handles[i]?.seekable ?: (item.src is SendSource.LocalFile || item.spool != null)
                if (seekable) missing.forEach { c -> tasks += Task(i, listOf(c)) }
                else tasks += Task(i, missing) // non-seekable: one connection streams this file in order
            }
            val haveLog = (0 until items.size).filter { !have[it].isEmpty }.joinToString { "$it:${Proto.toRanges(have[it])}" }
            Log.i(TAG, "v1.1 session: have=[${haveLog}] ($haveChunks chunks, $haveBytes bytes already there); sending ${tasks.sumOf { it.chunks.size }} chunks")
            Transfers.update(id) {
                it.copy(state = TState.ACTIVE, dataStartedAt = start, done = haveBytes, resumedFrom = haveBytes,
                    note = if (haveBytes > 0) "Resuming…" else null)
            }
            val tracker = ProgressTracker(id, haveBytes)
            val streams = resp.optInt("streams", 1).coerceIn(1, Proto.MAX_SEND_STREAMS)
            val workers = minOf(streams, maxOf(1, tasks.size))
            val error = AtomicReference<Exception?>(null)
            val dataSockets: MutableSet<Socket> = ConcurrentHashMap.newKeySet()
            val session = resp.optString("session")
            val threads = (0 until workers).map { w ->
                Thread({
                    val ds = Socket()
                    dataSockets += ds
                    Transfers.attach(id, ds)
                    try {
                        dataWorker(job, ds, session, tasks, items, chunkSize, tracker, error)
                    } catch (e: Exception) {
                        if (error.compareAndSet(null, e)) {
                            // unblock everyone else
                            dataSockets.forEach { runCatching { it.close() } }
                        }
                    } finally {
                        runCatching { ds.close() }
                        Transfers.detach(id, ds)
                    }
                }, "ferry-data-$w").apply { isDaemon = true; start() }
            }
            s.soTimeout = 0
            threads.forEach { it.join() }
            error.get()?.let { throw it }
            if (Transfers.isCancelled(id)) throw CancellationException()
            tracker.flush()
            Proto.writeFrame(out, JSONObject().put("type", "complete"))
            s.soTimeout = 180_000
            return readDone(job, inp, offer)
        } finally {
            runCatching { s.close() }
            Transfers.detach(id, s)
        }
    }

    private class Task(val file: Int, val chunks: List<Long>)

    private fun dataWorker(
        job: Job, ds: Socket, session: String, tasks: ConcurrentLinkedQueue<Task>, items: List<Item>,
        chunkSize: Long, tracker: ProgressTracker, error: AtomicReference<Exception?>,
    ) {
        ds.sendBufferSize = Proto.SOCK_BUF
        ds.tcpNoDelay = true
        ds.keepAlive = true
        ds.connect(InetSocketAddress(job.peer.host, job.peer.port), 6000)
        ds.soTimeout = 60_000
        val out = BufferedOutputStream(ds.getOutputStream(), 64 * 1024)
        out.write(Proto.MAGIC); out.write(Proto.VERSION)
        Proto.writeFrame(out, JSONObject().put("type", "join").put("session", session))
        val buf = ByteArray(Proto.BUF)
        val bb = ByteBuffer.wrap(buf)
        while (error.get() == null && !Transfers.isCancelled(job.id)) {
            val task = tasks.poll() ?: break
            val item = items[task.file]
            val h = job.handles[task.file]
            if (h != null && h.seekable) {
                for (c in task.chunks) {
                    val len = Proto.chunkLen(item.size, chunkSize, c)
                    Proto.writeFrameNoFlush(out, chunkHeader(task.file, c, len))
                    var pos = c * chunkSize
                    var left = len
                    while (left > 0) {
                        bb.clear(); bb.limit(minOf(buf.size.toLong(), left).toInt())
                        val r = h.channel!!.read(bb, pos)
                        if (r <= 0) throw SourceError("${item.name} changed while sending (it got shorter)")
                        out.write(buf, 0, r)
                        pos += r; left -= r
                        tracker.add(r)
                    }
                }
            } else {
                // sequential source: read through, skipping chunks the receiver already has
                openStream(job, task.file, item).use { stream ->
                    var at = 0L
                    for (c in task.chunks) {
                        val startAt = c * chunkSize
                        skipFully(stream, startAt - at, buf)
                        val len = Proto.chunkLen(item.size, chunkSize, c)
                        Proto.writeFrameNoFlush(out, chunkHeader(task.file, c, len))
                        try {
                            Proto.copyExact(stream, out, len, buf) { n -> tracker.add(n) }
                        } catch (e: EOFException) { throw SourceError("${item.name} changed while sending (it got shorter)", e) }
                        at = startAt + len
                    }
                }
            }
        }
        Proto.writeFrame(out, JSONObject().put("type", "end"))
        out.flush()
        // let the receiver read everything; it closes after "end"
        runCatching { ds.shutdownOutput() }
        runCatching { ds.soTimeout = 30_000; ds.getInputStream().read() }
    }

    private fun chunkHeader(file: Int, chunk: Long, len: Long) =
        JSONObject().put("type", "chunk").put("index", file).put("chunk", chunk).put("length", len)

    private fun skipFully(inp: InputStream, n: Long, buf: ByteArray) {
        var left = n
        while (left > 0) {
            val r = inp.read(buf, 0, minOf(buf.size.toLong(), left).toInt())
            if (r < 0) throw SourceError("source ended early")
            left -= r
        }
    }

    private fun readDone(job: Job, inp: DataInputStream, offer: Offer): Outcome {
        val done = Proto.readFrame(inp)
        if (done.optBoolean("ok", false)) {
            Transfers.update(job.id) { it.copy(done = it.total, note = null) }
            Transfers.finish(job.id, TState.DONE)
            val t = Transfers.get(job.id)
            if (t != null && offer.totalSize > 0) {
                Log.i(TAG, "SENT ${offer.totalSize} bytes (${t.done - t.resumedFrom} this session, v1.1=${job.peerIsV11}) in ${t.finishedAt - t.dataStartedAt} ms = ${Fmt.speed(t.avgSpeed)}")
            }
            return Outcome.Done
        }
        val reason = done.optString("reason", "Receiver reported an error")
        if (reason == "incomplete" && job.peerIsV11) return Outcome.Retry(IOException("receiver reported missing chunks"))
        Transfers.finish(job.id, TState.FAILED, reason)
        return Outcome.Stop
    }

    // ------------------------------------------------------------------ sources

    private fun open(item: Item): Handle {
        item.spool?.let { f -> return FileInputStream(f).let { Handle(null, it.channel, true) } }
        return when (val src = item.src) {
            is SendSource.LocalFile -> Handle(null, FileInputStream(File(src.path)).channel, true)
            is SendSource.Content -> {
                val pfd = try { app.contentResolver.openFileDescriptor(src.uri, "r") } catch (e: Exception) { null }
                    ?: return Handle(null, null, false)
                val seekable = runCatching { Os.lseek(pfd.fileDescriptor, 0, OsConstants.SEEK_CUR); true }.getOrDefault(false) &&
                    pfd.statSize >= 0
                if (seekable) Handle(pfd, FileInputStream(pfd.fileDescriptor).channel, true)
                else { runCatching { pfd.close() }; Handle(null, null, false) }
            }
        }
    }

    /** A sequential stream of [item] from offset 0 (independent of the shared handle's position). */
    private fun openStream(job: Job, i: Int, item: Item): InputStream {
        val h = job.handles[i] ?: runCatching { open(item) }.getOrNull()?.also { job.handles[i] = it }
        if (h != null && h.seekable && h.channel != null) {
            val ch = h.channel
            var pos = 0L
            return object : InputStream() {
                override fun read(): Int { val b = ByteArray(1); return if (read(b, 0, 1) < 0) -1 else b[0].toInt() and 0xff }
                override fun read(b: ByteArray, off: Int, len: Int): Int {
                    val r = ch.read(ByteBuffer.wrap(b, off, len), pos)
                    if (r > 0) pos += r
                    return r
                }
            }
        }
        val src = item.src
        return try {
            when (src) {
                is SendSource.Content -> app.contentResolver.openInputStream(src.uri)
                is SendSource.LocalFile -> FileInputStream(src.path)
            } ?: throw SourceError("Can't open ${item.name}")
        } catch (e: SecurityException) {
            throw SourceError("No longer allowed to read ${item.name}. Pick it again to resume.", e)
        } catch (e: java.io.FileNotFoundException) {
            throw SourceError("${item.name} is no longer available", e)
        }
    }

    private fun titleFor(items: List<Item>): String {
        if (items.size == 1) return items[0].name.substringAfterLast('/')
        val tops = items.map { it.name.substringBefore('/', "") }.toSet()
        if (tops.size == 1 && tops.first().isNotEmpty()) return tops.first()
        return Fmt.count(items.size, "file")
    }

    /** Name, size, mtime, mime of a source. Unknown-size content is spooled to cache (exact size, seekable). */
    private fun resolve(src: SendSource): Item {
        when (src) {
            is SendSource.LocalFile -> {
                val f = File(src.path)
                if (!f.canRead()) throw SourceError("Can't read ${src.name}")
                return Item(src.name, f.length(), f.lastModified(), if (src.name.endsWith(".apk")) APK_MIME else null, src)
            }
            is SendSource.Content -> return resolveContent(src)
        }
    }

    private fun resolveContent(src: SendSource.Content): Item {
        val uri = src.uri
        val cr = app.contentResolver
        var name: String? = null
        var size: Long? = null
        var mtime = 0L
        if (uri.scheme == "file") {
            val f = File(uri.path ?: "")
            name = f.name; size = if (f.isFile) f.length() else null; mtime = f.lastModified()
        } else {
            runCatching {
                cr.query(uri, null, null, null, null)?.use { c ->
                    if (c.moveToFirst()) {
                        val ni = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                        val si = c.getColumnIndex(OpenableColumns.SIZE)
                        if (ni >= 0 && !c.isNull(ni)) name = c.getString(ni)
                        if (si >= 0 && !c.isNull(si)) size = c.getLong(si)
                        mtime = mtimeFrom(c)
                    }
                }
            }
        }
        val finalName = (name ?: uri.lastPathSegment?.substringAfterLast('/') ?: "file")
            .replace('/', '_').ifBlank { "file" }
        val mime = runCatching { cr.getType(uri) }.getOrNull()
        val known = size
        if (known == null || known < 0) {
            val dir = File(app.cacheDir, "send").apply { mkdirs() }
            val tmp = File(dir, UUID.randomUUID().toString())
            try {
                (cr.openInputStream(uri) ?: throw SourceError("Can't open $finalName")).use { input ->
                    tmp.outputStream().use { input.copyTo(it, Proto.BUF) }
                }
            } catch (e: SecurityException) { throw SourceError("Not allowed to read $finalName", e) }
            catch (e: java.io.FileNotFoundException) { throw SourceError("$finalName is not available", e) }
            return Item(finalName, tmp.length(), mtime, mime, src, spool = tmp)
        }
        return Item(finalName, known, mtime, mime, src)
    }

    /** DocumentsContract COLUMN_LAST_MODIFIED (ms) or MediaStore DATE_MODIFIED (s), else 0. */
    private fun mtimeFrom(c: android.database.Cursor): Long {
        val di = c.getColumnIndex(DocumentsContract.Document.COLUMN_LAST_MODIFIED)
        if (di >= 0 && !c.isNull(di)) return c.getLong(di)
        val mi = c.getColumnIndex(MediaStore.MediaColumns.DATE_MODIFIED)
        if (mi >= 0 && !c.isNull(mi)) return c.getLong(mi) * 1000
        return 0
    }

    // ------------------------------------------------------------------ persistence (Resume after restart)

    private fun restorePersisted() {
        for (rec in SendStore.loadAll()) {
            val peer = rec.peer
            val sources = rec.items.map { it.src }
            val id = Transfers.create {
                Transfer(it, Dir.OUT, peer.id, peer.name, rec.title, rec.items.size, rec.items.sumOf { i -> i.size },
                    state = TState.PAUSED, message = "Ferry was closed · tap Resume")
            }
            val job = Job(id, peer, sources, null)
            job.items = rec.items.map { Item(it.name, it.size, it.mtime, it.mime, it.src) }
            job.persistKey = rec.key
            jobs[id] = job
            Transfers.setOnCancel(id) { forget(job) }
        }
    }

    /** Best effort: keep read access to picked documents across restarts. */
    fun persistAccess(ctx: Context, uris: List<Uri>) {
        for (u in uris) runCatching {
            ctx.contentResolver.takePersistableUriPermission(u, Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
    }

    @Suppress("unused")
    private fun ContentResolver.safeType(u: Uri) = runCatching { getType(u) }.getOrNull()
}

/** Persists outgoing jobs so an interrupted send can be resumed after the app was killed. */
object SendStore {
    class Item(val name: String, val size: Long, val mtime: Long, val mime: String?, val src: SendSource)
    class Record(val key: String, val peer: Peer, val title: String, val items: List<Item>)

    private lateinit var dir: File

    fun init(ctx: Context) { dir = File(ctx.filesDir, "sends").apply { mkdirs() } }

    @Synchronized
    fun save(peer: Peer, items: List<Item>, title: String): String? {
        // spooled (unknown-size) sources can't be reopened after a restart; only persist reopenable ones
        val key = UUID.randomUUID().toString()
        val o = JSONObject().apply {
            put("peer", JSONObject().put("id", peer.id).put("name", peer.name).put("platform", peer.platform)
                .put("host", peer.host).put("port", peer.port).put("manual", peer.manual))
            put("title", title); put("created", System.currentTimeMillis())
            put("items", JSONArray().apply {
                items.forEach { i ->
                    put(JSONObject().apply {
                        put("name", i.name); put("size", i.size); put("mtime", i.mtime); put("mime", i.mime ?: JSONObject.NULL)
                        when (val s = i.src) {
                            is SendSource.Content -> put("uri", s.uri.toString())
                            is SendSource.LocalFile -> { put("path", s.path); put("pname", s.name) }
                        }
                    })
                }
            })
        }
        val bytes = o.toString()
        if (bytes.length > 4_000_000) return null
        return runCatching { File(dir, "$key.json").writeText(bytes); key }.getOrNull()
    }

    @Synchronized
    fun remove(key: String) { File(dir, "$key.json").delete() }

    @Synchronized
    fun loadAll(): List<Record> {
        val now = System.currentTimeMillis()
        return dir.listFiles { f -> f.name.endsWith(".json") }.orEmpty().mapNotNull { f ->
            runCatching {
                val o = JSONObject(f.readText())
                if (now - o.optLong("created") > ResumeStore.TTL_MS) { f.delete(); return@runCatching null }
                val p = o.getJSONObject("peer")
                val peer = Peer(p.getString("id"), p.getString("name"), p.optString("platform"), p.getString("host"),
                    p.getInt("port"), p.optBoolean("manual"))
                val arr = o.getJSONArray("items")
                val items = (0 until arr.length()).map { k ->
                    val i = arr.getJSONObject(k)
                    val src = if (i.has("uri")) SendSource.Content(Uri.parse(i.getString("uri")))
                    else SendSource.LocalFile(i.getString("path"), i.getString("pname"))
                    Item(i.getString("name"), i.getLong("size"), i.optLong("mtime"), if (i.isNull("mime")) null else i.optString("mime"), src)
                }
                Record(f.name.removeSuffix(".json"), peer, o.optString("title", "Files"), items)
            }.onFailure { f.delete() }.getOrNull()
        }
    }
}
