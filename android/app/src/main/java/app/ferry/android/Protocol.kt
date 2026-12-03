package app.ferry.android

import org.json.JSONArray
import org.json.JSONObject
import java.io.DataInputStream
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.security.MessageDigest
import java.util.BitSet

/** Ferry wire protocol v1 + v1.1 extensions (see PROTOCOL.md). */
object Proto {
    const val TCP_PORT = 47000
    const val UDP_PORT = 47001
    const val SERVICE_TYPE = "_ferry._tcp"
    const val VERSION = 1
    val MAGIC = byteArrayOf(0x46, 0x45, 0x52, 0x59) // "FERY"
    const val MAX_FRAME = 1 shl 20
    const val BUF = 1 shl 20
    const val SOCK_BUF = 4 shl 20
    const val DECISION_TIMEOUT_MS = 120_000L

    // v1.1
    const val CHUNK_SIZE = 4L shl 20
    val CAPS = listOf("resume", "multistream")
    /** Max parallel data connections we open as a sender. */
    const val MAX_SEND_STREAMS = 4
    /** Max parallel data connections we allow as a receiver. */
    const val RECV_STREAMS = 4
    /** Accepted chunk sizes from a sender (outside this range we fall back to v1). */
    const val MIN_CHUNK = 64L shl 10
    const val MAX_CHUNK = 64L shl 20
    /** Upper bound on the total chunk count of a resumable session (bounds memory of the bitsets). */
    const val MAX_TOTAL_CHUNKS = 4_000_000L
    /** Sanity bound on a single file / total offer (16 TiB): keeps every offset computation far from overflow. */
    const val MAX_SIZE = 1L shl 44

    fun encodeFrame(json: JSONObject): ByteArray {
        val b = json.toString().toByteArray(Charsets.UTF_8)
        if (b.size > MAX_FRAME) throw FrameTooLarge(b.size)
        return b
    }

    fun writeFrame(out: OutputStream, json: JSONObject) {
        val b = encodeFrame(json)
        val hdr = byteArrayOf(
            (b.size ushr 24).toByte(), (b.size ushr 16).toByte(),
            (b.size ushr 8).toByte(), b.size.toByte()
        )
        out.write(hdr)
        out.write(b)
        out.flush()
    }

    /** Writes a frame header + body into [out] without flushing (used before raw chunk bytes). */
    fun writeFrameNoFlush(out: OutputStream, json: JSONObject) {
        val b = encodeFrame(json)
        out.write(byteArrayOf((b.size ushr 24).toByte(), (b.size ushr 16).toByte(), (b.size ushr 8).toByte(), b.size.toByte()))
        out.write(b)
    }

    fun readFrame(inp: DataInputStream): JSONObject {
        val len = inp.readInt().toLong() and 0xffffffffL
        if (len > MAX_FRAME) throw IOException("frame too large ($len)")
        val b = ByteArray(len.toInt())
        inp.readFully(b)
        return try { JSONObject(String(b, Charsets.UTF_8)) } catch (e: org.json.JSONException) { throw IOException("bad frame JSON", e) }
    }

    fun response(accepted: Boolean, reason: String? = null) = JSONObject().apply {
        put("type", "response"); put("accepted", accepted)
        if (reason != null) put("reason", reason)
    }

    fun done(ok: Boolean, reason: String? = null) = JSONObject().apply {
        put("type", "done"); put("ok", ok)
        if (reason != null) put("reason", reason)
    }

    /** Copies exactly [count] bytes; throws EOFException if the stream ends early. */
    inline fun copyExact(
        inp: InputStream, out: OutputStream, count: Long, buf: ByteArray,
        onBytes: (Int) -> Unit
    ) {
        var left = count
        while (left > 0) {
            val n = inp.read(buf, 0, minOf(buf.size.toLong(), left).toInt())
            if (n < 0) throw EOFException("stream ended with $left bytes left")
            out.write(buf, 0, n)
            left -= n
            onBytes(n)
        }
    }

    /** Reads exactly [n] bytes into buf[0, n). */
    fun readFully(inp: InputStream, buf: ByteArray, n: Int) {
        var off = 0
        while (off < n) {
            val r = inp.read(buf, off, n - off)
            if (r < 0) throw EOFException("stream ended with ${n - off} bytes left")
            off += r
        }
    }

    // ------------------------------------------------------------------ chunks (overflow-safe)

    /** ceil(size / chunkSize); 0 for an empty file. */
    fun chunkCount(size: Long, chunkSize: Long): Long =
        if (size <= 0) 0 else (size - 1) / chunkSize + 1

    /** Exact byte length of chunk [chunk] of a file of [size] bytes. */
    fun chunkLen(size: Long, chunkSize: Long, chunk: Long): Long {
        val start = chunk * chunkSize // chunk < chunkCount, size <= MAX_SIZE: no overflow
        return minOf(chunkSize, size - start)
    }

    fun transferId(senderId: String, files: List<FileEntry>): String {
        val sb = StringBuilder(senderId).append('\n')
        for (f in files) sb.append(f.name).append('\t').append(f.size).append('\t').append(f.mtime).append('\n')
        val d = MessageDigest.getInstance("SHA-256").digest(sb.toString().toByteArray(Charsets.UTF_8))
        return hex(d).substring(0, 32)
    }

    fun hex(b: ByteArray): String {
        val sb = StringBuilder(b.size * 2)
        for (x in b) sb.append(String.format("%02x", x.toInt() and 0xff))
        return sb.toString()
    }

    fun randomToken(): String {
        val b = ByteArray(16)
        java.security.SecureRandom().nextBytes(b)
        return hex(b)
    }

    fun isHex32(s: String?) = s != null && s.length == 32 && s.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' }

    /** BitSet of completed chunks -> [[start,end), ...] */
    fun toRanges(bits: BitSet): JSONArray {
        val arr = JSONArray()
        var i = bits.nextSetBit(0)
        while (i >= 0) {
            val end = bits.nextClearBit(i)
            arr.put(JSONArray().put(i).put(end))
            i = bits.nextSetBit(end)
        }
        return arr
    }

    /** Parses ranges, clamped to [0, limit). Malformed entries are ignored. */
    fun fromRanges(arr: JSONArray?, limit: Long): BitSet {
        val bits = BitSet()
        if (arr == null) return bits
        val lim = minOf(limit, Int.MAX_VALUE.toLong()).toInt()
        for (k in 0 until arr.length()) {
            val r = arr.optJSONArray(k) ?: continue
            if (r.length() != 2) continue
            val s = r.optLong(0, -1); val e = r.optLong(1, -1)
            if (s < 0 || e <= s) continue
            val a = minOf(s, lim.toLong()).toInt(); val b = minOf(e, lim.toLong()).toInt()
            if (b > a) bits.set(a, b)
        }
        return bits
    }

    // ------------------------------------------------------------------ names

    private val BAD_CHARS = setOf('\\', ':', '"', '*', '<', '>', '?', '|')

    /**
     * Sanitizes an offered name into safe path components (never empty, never escaping the
     * Ferry folder). Per protocol: split on '/', drop empty/./.. components, replace \ : NUL and
     * control characters with _, trim each component to <= 200 UTF-8 bytes. On Android we additionally
     * replace the characters MediaStore/FAT would reject (" * < > ? |) so the final name is predictable.
     * Trailing dots/spaces are stripped (FAT-style filesystems and MediaStore drop them silently).
     */
    fun sanitize(name: String): List<String> {
        val parts = name.split('/').mapNotNull { raw ->
            if (raw.isEmpty() || raw == "." || raw == "..") return@mapNotNull null
            val sb = StringBuilder()
            for (c in raw) sb.append(if (c.code < 0x20 || c.code == 0x7f || c in BAD_CHARS) '_' else c)
            val trimmed = trimUtf8(sb.toString(), 200).trim().trimEnd('.', ' ')
            if (trimmed.isEmpty() || trimmed == "." || trimmed == "..") null else trimmed
        }
        return parts.ifEmpty { listOf("file") }
    }

    private fun trimUtf8(s: String, maxBytes: Int): String {
        if (s.toByteArray(Charsets.UTF_8).size <= maxBytes) return s
        val sb = StringBuilder()
        var bytes = 0
        var i = 0
        while (i < s.length) {
            val cp = s.codePointAt(i)
            val str = String(Character.toChars(cp))
            val n = str.toByteArray(Charsets.UTF_8).size
            if (bytes + n > maxBytes) break
            sb.append(str); bytes += n
            i += Character.charCount(cp)
        }
        return sb.toString()
    }

    /** "photo.jpg", 1 -> "photo (1).jpg" */
    fun withSuffix(name: String, n: Int): String {
        val dot = name.lastIndexOf('.')
        return if (dot > 0) "${name.substring(0, dot)} ($n)${name.substring(dot)}" else "$name ($n)"
    }
}

class FrameTooLarge(val bytes: Int) : IOException("JSON frame too large ($bytes bytes > 1 MiB)")

/** [mtime] is local-only (feeds transferId); it is not sent on the wire. */
data class FileEntry(val name: String, val size: Long, val mime: String?, val mtime: Long = 0)

data class Offer(
    val senderId: String,
    val senderName: String,
    val platform: String,
    val files: List<FileEntry>,
    val totalSize: Long,
    val text: String?,
    val caps: List<String> = emptyList(),
    val transferId: String? = null,
    val chunkSize: Long = 0,
) {
    val multistream get() = "multistream" in caps && transferId != null

    fun toJson(includeMime: Boolean = true): JSONObject = JSONObject().apply {
        put("type", "offer")
        put("senderId", senderId)
        put("senderName", senderName)
        put("platform", platform)
        put("files", JSONArray().apply {
            files.forEach { f ->
                put(JSONObject().apply {
                    put("name", f.name); put("size", f.size)
                    if (includeMime) put("mime", f.mime ?: JSONObject.NULL)
                })
            }
        })
        put("totalSize", totalSize)
        put("text", text ?: JSONObject.NULL)
        if (caps.isNotEmpty()) put("caps", JSONArray(caps))
        if (transferId != null) put("transferId", transferId)
        if (chunkSize > 0) put("chunkSize", chunkSize)
    }

    /** Offer JSON that fits in one frame: drops mime fields if needed, else throws a clear error. */
    fun toFittingJson(): JSONObject {
        val full = toJson(true)
        if (full.toString().toByteArray(Charsets.UTF_8).size <= Proto.MAX_FRAME) return full
        val slim = toJson(false)
        if (slim.toString().toByteArray(Charsets.UTF_8).size <= Proto.MAX_FRAME) return slim
        throw IOException("Too many files for one transfer (${files.size}). Send them in smaller batches or zip the folder.")
    }

    companion object {
        fun fromJson(o: JSONObject): Offer {
            if (o.optString("type") != "offer") throw IOException("expected offer")
            val arr = o.optJSONArray("files") ?: JSONArray()
            var total = 0L
            val files = (0 until arr.length()).map { i ->
                val f = arr.optJSONObject(i) ?: throw IOException("bad file entry")
                val sizeAny = f.opt("size")
                if (sizeAny !is Number) throw IOException("bad size")
                val sizeD = sizeAny.toDouble()
                if (sizeD < 0 || sizeD > Proto.MAX_SIZE.toDouble()) throw IOException("size out of range")
                val size = sizeAny.toLong()
                total = try { Math.addExact(total, size) } catch (e: ArithmeticException) { throw IOException("total size overflow") }
                if (total > Proto.MAX_SIZE) throw IOException("total size out of range")
                FileEntry(
                    f.optString("name", "file"), size,
                    if (f.isNull("mime")) null else f.optString("mime").ifBlank { null }
                )
            }
            val capsArr = o.optJSONArray("caps")
            val caps = if (capsArr == null) emptyList() else (0 until capsArr.length()).mapNotNull { capsArr.optString(it, null) }
            val tid = o.optString("transferId", "").takeIf { Proto.isHex32(it) }?.lowercase()
            val cs = o.optLong("chunkSize", 0)
            return Offer(
                senderId = o.optString("senderId", ""),
                senderName = o.optString("senderName", "Unknown device").ifBlank { "Unknown device" }.take(100),
                platform = o.optString("platform", ""),
                files = files,
                totalSize = total,
                text = if (o.isNull("text") || !o.has("text")) null else o.optString("text"),
                caps = caps,
                transferId = tid,
                chunkSize = cs,
            )
        }
    }
}
