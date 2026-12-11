package dev.dirijor.android.data

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import dev.dirijor.android.model.Outgoing
import dev.dirijor.android.model.Project
import dev.dirijor.android.model.Session
import dev.dirijor.android.model.SessionList
import dev.dirijor.android.model.json
import dev.dirijor.android.model.objects
import dev.dirijor.android.model.str
import dev.dirijor.android.net.Api
import dev.dirijor.android.net.Backoff
import dev.dirijor.android.net.NotDiri
import dev.dirijor.android.net.Refused
import dev.dirijor.android.net.enc
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException

enum class Connection { Connecting, Connected, Lost }

/** Everything known about one Mac. Nothing here runs unless [run] is being collected by a visible screen. */
class MacLink(val mac: Mac, private val context: Context, val notebook: Notebook, val scope: CoroutineScope) {
    val api = Api(mac.base, mac.token)

    var connection by mutableStateOf(Connection.Connecting)
        private set
    /** Why the Mac turned this phone away, when it did. */
    var problem by mutableStateOf("")
        private set
    var loaded by mutableStateOf(false)
        private set
    var list by mutableStateOf(SessionList(emptyList(), emptyList(), emptyList()))
        private set

    private val chats = HashMap<String, ChatModel>()
    private val kicks = MutableSharedFlow<Unit>(extraBufferCapacity = 1, onBufferOverflow = BufferOverflow.DROP_OLDEST)

    fun session(id: String): Session? = list.sessions.firstOrNull { it.id == id }
    fun project(id: String): Project? = list.projects.firstOrNull { it.id == id }
    fun chat(id: String): ChatModel = chats.getOrPut(id) { ChatModel(this, id) }

    fun kick() { kicks.tryEmit(Unit) }

    /** Sleeps before another try, or wakes early when the network comes back. */
    suspend fun pause(ms: Long) { withTimeoutOrNull(ms) { kicks.first() } }

    suspend fun run() = coroutineScope {
        launch { watchNetwork() }
        launch { resend() }
        val backoff = Backoff(500, 15_000)
        // A short gap is not news. A Mac that stays silent is, even while a connection seems open.
        var silence: Job? = null
        while (true) {
            if (silence == null) silence = launch { delay(5_000); connection = Connection.Lost }
            try {
                api.events("/api/events").collect { event ->
                    when (event.name) {
                        "ready" -> {
                            refresh()
                            silence?.cancel()
                            silence = null
                            connection = Connection.Connected
                            problem = ""
                            backoff.reset()
                            kick()
                        }
                        "session.created", "session.updated" ->
                            JSONObject(event.data).optJSONObject("params")?.optJSONObject("session")?.let { put(Session.parse(it)) }
                        "session.removed" -> JSONObject(event.data).optJSONObject("params")?.str("sessionID")?.let(::drop)
                        "sidebar" -> refresh()
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                problem = (e as? Refused)?.let { if (it.code == 401) CODE_OLD else if (it.code == 403) OTHER_ACCOUNT else "" }.orEmpty()
            }
            val wait = backoff.take()
            if (wait > 500 || !loaded || problem.isNotEmpty()) connection = Connection.Lost
            pause(wait)
        }
    }

    suspend fun refresh() {
        list = SessionList.parse(api.get("/api/sessions"))
        loaded = true
    }

    private suspend fun watchNetwork() {
        val manager = context.getSystemService(ConnectivityManager::class.java)
        val callback = object : ConnectivityManager.NetworkCallback() { override fun onAvailable(network: Network) = kick() }
        manager.registerDefaultNetworkCallback(callback)
        try { kotlinx.coroutines.awaitCancellation() } finally { manager.unregisterNetworkCallback(callback) }
    }

    fun put(s: Session) {
        if (s.id.isEmpty()) return
        val at = list.sessions.indexOfFirst { it.id == s.id }
        list = list.copy(sessions = if (at < 0) list.sessions + s else list.sessions.toMutableList().also { it[at] = s })
        // A session in a folder not seen before brings its project's name with the next list.
        if (s.projectId.isNotEmpty() && project(s.projectId) == null) scope.launch { runCatching { refresh() } }
    }

    private fun drop(id: String) {
        list = list.copy(sessions = list.sessions.filter { it.id != id })
        chats.remove(id)
    }

    fun post(id: String, what: String, body: JSONObject = JSONObject(), failed: (String) -> Unit = {}) {
        scope.launch {
            try { api.post("/api/session/${enc(id)}/$what", body) } catch (e: IOException) { failed(sentence(e)) }
        }
    }

    // MARK: Unsent messages. They outlive the screen and the app, until the Mac has them.

    val outbox = mutableStateMapOf<String, List<Outgoing>>().apply {
        val saved = notebook.json("outbox:${mac.base}")
        saved.keys().forEach { id -> put(id, (saved.opt(id) as? JSONArray).objects().map(Outgoing::parse)) }
    }
    private val sending = HashSet<String>()

    fun editOutbox(session: String, change: (List<Outgoing>) -> List<Outgoing>) {
        val next = change(outbox[session].orEmpty())
        if (next.isEmpty()) outbox.remove(session) else outbox[session] = next
        notebook["outbox:${mac.base}"] =
            if (outbox.isEmpty()) "" else json(*outbox.map { (id, items) -> id to items.map { it.toJson() } }.toTypedArray()).toString()
    }

    fun send(session: String, item: Outgoing) {
        editOutbox(session) { all -> all.filter { it.id != item.id } + item }
        scope.launch { flush(session) }
    }

    /** One after another, so messages arrive in the order they were written. */
    private suspend fun flush(session: String) {
        if (!sending.add(session)) return
        try {
            while (true) {
                val item = outbox[session].orEmpty().firstOrNull { it.refusal.isEmpty() && it.accepted.isEmpty() } ?: return
                fun edit(change: (Outgoing) -> Outgoing?) =
                    editOutbox(session) { all -> all.mapNotNull { if (it.id == item.id) change(it) else it } }
                try {
                    val body = json("text" to item.text, "submit" to true, "id" to item.id, "mode" to item.mode.ifEmpty { null })
                    val mid = api.post("/api/session/${enc(session)}/send", body, 30_000).str("messageId")
                    if (connection == Connection.Lost) kick() // it answers again, so the streams need not wait
                    val transcript = chats[session]?.transcript
                    edit { it.copy(waiting = false, accepted = mid).takeUnless { o -> mid.isEmpty() || (transcript != null && o.arrived(transcript)) } }
                } catch (e: Refused) {
                    if (e.code >= 500) { edit { it.copy(waiting = true) }; return }
                    edit { it.copy(waiting = false, refusal = sentence(e)) }
                } catch (e: IOException) {
                    edit { it.copy(waiting = true) }
                    return
                }
            }
        } finally {
            sending.remove(session)
        }
    }

    /** Tries again every few seconds, but only while something waits. */
    private suspend fun resend() {
        snapshotFlow { outbox.values.any { all -> all.any { it.waiting } } }.collectLatest { waiting ->
            while (waiting) {
                outbox.filterValues { all -> all.any { it.waiting } }.keys.toList().forEach { flush(it) }
                pause(3_000)
                delay(200)
            }
        }
    }

    companion object {
        const val CODE_OLD = "That code no longer works. Scan the current code in Phone access on your Mac."
        const val OTHER_ACCOUNT = "This phone uses another Tailscale account. Sign in with the same one as your Mac."
        const val MISMATCH = "Diri on your Mac and on this phone don’t match. Update both, then scan again."
        const val UNREACHED = "Couldn’t reach your Mac. Check that it’s awake with Diri open, and that Tailscale is connected on both."

        /** What to tell someone about a failed request. */
        fun sentence(e: Throwable): String = when {
            e is Refused && e.code == 401 -> CODE_OLD
            e is Refused && e.reason.isNotEmpty() -> e.reason.replaceFirstChar { it.uppercase() }.let { if (it.last() in ".!?") it else "$it." }
            e is Refused -> "Your Mac couldn’t do that."
            e is NotDiri -> MISMATCH
            else -> "Couldn’t reach your Mac."
        }
    }
}
