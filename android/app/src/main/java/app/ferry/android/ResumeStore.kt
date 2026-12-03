package app.ferry.android

import android.content.Context
import android.net.Uri
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.security.MessageDigest
import java.util.BitSet

/**
 * Receiver-side partial state per (senderId, transferId), persisted as JSON in filesDir/resume
 * for 7 days (PROTOCOL.md "Resume"). The partial bytes live in MediaStore pending items.
 */
class RxFile(
    val name: String,
    val size: Long,
    val chunks: Int,
    /** MediaStore pending item, once created. */
    var uri: String? = null,
    /** Resolved relative folder under Download/Ferry/ ("" for top level) and display name requested. */
    var rel: String = "",
    var display: String = "",
    val done: BitSet = BitSet(),
) {
    val complete get() = done.cardinality() >= chunks
    fun doneBytes(chunkSize: Long): Long {
        if (chunks == 0) return 0
        val c = done.cardinality().toLong()
        // all chunks but the last are full-size
        return if (done.get(chunks - 1)) (c - 1) * chunkSize + Proto.chunkLen(size, chunkSize, (chunks - 1).toLong()) else c * chunkSize
    }
}

class RxState(
    val senderId: String,
    val transferId: String,
    val chunkSize: Long,
    val files: List<RxFile>,
    /** top-level folder name -> resolved name ("Photos" -> "Photos (1)") */
    val folders: MutableMap<String, String> = HashMap(),
    var accepted: Boolean = false,
    var createdAt: Long = System.currentTimeMillis(),
    var updatedAt: Long = System.currentTimeMillis(),
) {
    val key get() = ResumeStore.key(senderId, transferId)
    fun doneBytes() = files.sumOf { it.doneBytes(chunkSize) }

    fun matches(o: Offer): Boolean =
        o.chunkSize == chunkSize && o.files.size == files.size &&
            o.files.indices.all { o.files[it].name == files[it].name && o.files[it].size == files[it].size }

    fun toJson(): JSONObject = JSONObject().apply {
        put("senderId", senderId); put("transferId", transferId); put("chunkSize", chunkSize)
        put("accepted", accepted); put("createdAt", createdAt); put("updatedAt", updatedAt)
        put("folders", JSONObject(folders as Map<*, *>))
        put("files", JSONArray().apply {
            files.forEach { f ->
                put(JSONObject().apply {
                    put("name", f.name); put("size", f.size); put("chunks", f.chunks)
                    put("uri", f.uri ?: JSONObject.NULL); put("rel", f.rel); put("display", f.display)
                    put("done", Proto.toRanges(f.done))
                })
            }
        })
    }

    companion object {
        fun fromJson(o: JSONObject): RxState {
            val arr = o.getJSONArray("files")
            val files = (0 until arr.length()).map { i ->
                val f = arr.getJSONObject(i)
                val chunks = f.getInt("chunks")
                RxFile(
                    f.getString("name"), f.getLong("size"), chunks,
                    if (f.isNull("uri")) null else f.getString("uri"),
                    f.optString("rel", ""), f.optString("display", ""),
                    Proto.fromRanges(f.optJSONArray("done"), chunks.toLong()),
                )
            }
            val fo = o.optJSONObject("folders") ?: JSONObject()
            val folders = HashMap<String, String>()
            fo.keys().forEach { k -> folders[k] = fo.getString(k) }
            return RxState(
                o.getString("senderId"), o.getString("transferId"), o.getLong("chunkSize"), files, folders,
                o.optBoolean("accepted"), o.optLong("createdAt"), o.optLong("updatedAt"),
            )
        }
    }
}

object ResumeStore {
    private const val TAG = "FerryResume"
    const val TTL_MS = 7L * 24 * 60 * 60 * 1000
    private lateinit var dir: File
    private lateinit var app: Context

    fun init(ctx: Context) {
        app = ctx.applicationContext
        dir = File(app.filesDir, "resume").apply { mkdirs() }
    }

    fun key(senderId: String, transferId: String): String {
        val d = MessageDigest.getInstance("SHA-256").digest("$senderId\n$transferId".toByteArray(Charsets.UTF_8))
        return Proto.hex(d).substring(0, 32)
    }

    private fun file(key: String) = File(dir, "$key.json")

    @Synchronized
    fun load(senderId: String, transferId: String): RxState? {
        val f = file(key(senderId, transferId))
        if (!f.exists()) return null
        return runCatching { RxState.fromJson(JSONObject(f.readText())) }
            .onFailure { Log.w(TAG, "corrupt state ${f.name}", it); f.delete() }
            .getOrNull()
            ?.takeIf { it.senderId == senderId && it.transferId == transferId }
    }

    /** Atomic write (tmp + rename) so a kill mid-save never corrupts the state. */
    @Synchronized
    fun save(s: RxState) {
        s.updatedAt = System.currentTimeMillis()
        val f = file(s.key)
        val tmp = File(dir, "${s.key}.tmp")
        runCatching {
            tmp.writeText(s.toJson().toString())
            if (!tmp.renameTo(f)) { f.delete(); tmp.renameTo(f) }
        }.onFailure { Log.w(TAG, "save failed", it) }
    }

    /** Writes an already-serialized snapshot (taken before the data it describes was synced). */
    @Synchronized
    fun saveJson(key: String, json: String) {
        val f = file(key)
        val tmp = File(dir, "$key.tmp")
        runCatching {
            tmp.writeText(json)
            if (!tmp.renameTo(f)) { f.delete(); tmp.renameTo(f) }
        }.onFailure { Log.w(TAG, "save failed", it) }
    }

    @Synchronized
    fun remove(key: String) { file(key).delete() }

    /** Deletes the state and every pending MediaStore item it owns (explicit cancel/decline, or expiry). */
    fun discard(s: RxState) {
        for (f in s.files) {
            val u = f.uri ?: continue
            runCatching { app.contentResolver.delete(Uri.parse(u), null, null) }
        }
        remove(s.key)
        Log.i(TAG, "discarded partial state ${s.transferId}")
    }

    /** Drops states (and their pending items) not touched for 7 days. */
    fun expire() {
        val now = System.currentTimeMillis()
        val list = synchronized(this) { dir.listFiles { f -> f.name.endsWith(".json") }.orEmpty().toList() }
        for (f in list) {
            val s = runCatching { RxState.fromJson(JSONObject(f.readText())) }.getOrNull()
            if (s == null) { f.delete(); continue }
            if (now - s.updatedAt > TTL_MS || s.updatedAt > now + TTL_MS) discard(s)
        }
        dir.listFiles { f -> f.name.endsWith(".tmp") }?.forEach { it.delete() }
    }
}
