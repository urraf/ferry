package app.ferry.android

import android.content.Context
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.atomic.AtomicInteger

/** Incoming offers waiting for a human decision (notification + in-app dialog). */
object Offers {
    /** Debug builds only (set by DebugReceiver): accept every offer without asking. */
    @Volatile var debugAutoAcceptAll = false

    class Pending(val key: Int, val offer: Offer, val fromIp: String) {
        /** true/false = user decision, null = sender gave up (withdrawn). */
        val decision = CompletableDeferred<Boolean?>()
    }

    private val keys = AtomicInteger(1)
    private val _pending = MutableStateFlow<List<Pending>>(emptyList())
    val pending: StateFlow<List<Pending>> = _pending

    /** Suspends until accepted/declined; null on timeout. */
    suspend fun ask(ctx: Context, offer: Offer, fromIp: String, onKey: (Int) -> Unit = {}): Boolean? {
        val p = Pending(keys.getAndIncrement(), offer, fromIp)
        onKey(p.key)
        _pending.update { it + p }
        val inApp = AppState.foreground
        Notifs.offer(ctx, p, inApp)
        if (inApp) Sounds.incoming()
        try {
            return withTimeoutOrNull(Proto.DECISION_TIMEOUT_MS) { p.decision.await() }
        } finally {
            _pending.update { l -> l.filterNot { it.key == p.key } }
            Notifs.cancel(ctx, Notifs.offerNotifId(p.key))
        }
    }

    /** The sender disconnected while we were asking: withdraw the popup/notification. */
    fun withdraw(key: Int) { _pending.value.firstOrNull { it.key == key }?.decision?.complete(null) }

    fun decide(key: Int, accept: Boolean, always: Boolean = false) {
        val p = _pending.value.firstOrNull { it.key == key } ?: return
        if (accept && always && p.offer.senderId.isNotBlank()) Prefs.trust(p.offer.senderId, p.offer.senderName)
        p.decision.complete(accept)
    }

    fun describe(o: Offer): String =
        if (o.text != null) (if (singleUrl(o.text) != null) "A link" else "Some text")
        else "${Fmt.count(o.files.size, "file")} · ${Fmt.bytes(o.totalSize)}"

    fun singleUrl(text: String?): String? {
        val t = text?.trim() ?: return null
        if (t.any { it.isWhitespace() }) return null
        return if (t.startsWith("http://", true) || t.startsWith("https://", true)) t else null
    }
}
