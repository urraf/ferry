package app.ferry.android

import android.content.Context
import android.content.SharedPreferences
import android.os.Build
import android.provider.Settings
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

/** Persistent identity + settings. */
object Prefs {
    private lateinit var sp: SharedPreferences
    @Volatile private var initialized = false

    lateinit var deviceId: String
        private set

    private val _name = MutableStateFlow("")
    val name: StateFlow<String> = _name

    private val _receiving = MutableStateFlow(true)
    val receiving: StateFlow<Boolean> = _receiving

    /** id -> display name */
    private val _trusted = MutableStateFlow<Map<String, String>>(emptyMap())
    val trusted: StateFlow<Map<String, String>> = _trusted

    private val _sounds = MutableStateFlow(true)
    val sounds: StateFlow<Boolean> = _sounds
    private val _vibrate = MutableStateFlow(true)
    val vibrate: StateFlow<Boolean> = _vibrate

    /** "host:port" entries added by hand */
    private val _manual = MutableStateFlow<List<String>>(emptyList())
    val manual: StateFlow<List<String>> = _manual

    @Synchronized
    fun init(ctx: Context) {
        if (initialized) return
        sp = ctx.getSharedPreferences("ferry", Context.MODE_PRIVATE)
        deviceId = sp.getString("id", null) ?: UUID.randomUUID().toString().also {
            sp.edit().putString("id", it).apply()
        }
        _name.value = sp.getString("name", null)?.takeIf { it.isNotBlank() } ?: defaultName(ctx)
        _receiving.value = sp.getBoolean("receiving", true)
        _sounds.value = sp.getBoolean("sounds", true)
        _vibrate.value = sp.getBoolean("vibrate", true)
        _trusted.value = runCatching {
            val o = JSONObject(sp.getString("trusted", "{}")!!)
            o.keys().asSequence().associateWith { o.getString(it) }
        }.getOrDefault(emptyMap())
        _manual.value = runCatching {
            val a = JSONArray(sp.getString("manual", "[]")!!)
            (0 until a.length()).map { a.getString(it) }
        }.getOrDefault(emptyList())
        initialized = true
    }

    fun defaultName(ctx: Context): String =
        runCatching { Settings.Global.getString(ctx.contentResolver, "device_name") }.getOrNull()
            ?.takeIf { it.isNotBlank() }
            ?: Build.MODEL ?: "Android"

    val firstLaunch: Boolean get() = !sp.getBoolean("launched", false)
    fun markLaunched() = sp.edit().putBoolean("launched", true).apply()

    fun setName(n: String) {
        val v = n.trim().take(63).ifBlank { return }
        _name.value = v
        sp.edit().putString("name", v).apply()
    }

    fun setSounds(on: Boolean) { _sounds.value = on; sp.edit().putBoolean("sounds", on).apply() }
    fun setVibrate(on: Boolean) { _vibrate.value = on; sp.edit().putBoolean("vibrate", on).apply() }

    val onboarded: Boolean get() = sp.getBoolean("onboarded", false)
    fun markOnboarded() = sp.edit().putBoolean("onboarded", true).apply()

    fun setReceiving(on: Boolean) {
        _receiving.value = on
        sp.edit().putBoolean("receiving", on).apply()
    }

    fun isTrusted(id: String) = _trusted.value.containsKey(id)

    fun trust(id: String, name: String) {
        _trusted.value = _trusted.value + (id to name)
        saveTrusted()
    }

    fun untrust(id: String) {
        _trusted.value = _trusted.value - id
        saveTrusted()
    }

    private fun saveTrusted() {
        val o = JSONObject()
        _trusted.value.forEach { (k, v) -> o.put(k, v) }
        sp.edit().putString("trusted", o.toString()).apply()
    }

    fun addManual(hostPort: String) {
        if (hostPort in _manual.value) return
        _manual.value = _manual.value + hostPort
        saveManual()
    }

    fun removeManual(hostPort: String) {
        _manual.value = _manual.value - hostPort
        saveManual()
    }

    private fun saveManual() {
        sp.edit().putString("manual", JSONArray(_manual.value).toString()).apply()
    }
}
