package dev.dirijor.android.data

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import dev.dirijor.android.model.Message
import dev.dirijor.android.model.Outgoing
import dev.dirijor.android.model.Session
import dev.dirijor.android.model.Transcript
import dev.dirijor.android.model.flag
import dev.dirijor.android.model.json
import dev.dirijor.android.model.num
import dev.dirijor.android.model.objects
import dev.dirijor.android.model.str
import dev.dirijor.android.net.Backoff
import dev.dirijor.android.net.Refused
import dev.dirijor.android.net.enc
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import org.json.JSONObject
import java.io.IOException
import java.util.UUID

/** One open chat: its messages, its draft, and what can be done in it. */
class ChatModel(private val link: MacLink, val id: String) {
    private val root = "/api/session/${enc(id)}"

    var transcript by mutableStateOf(Transcript())
        private set
    var loaded by mutableStateOf(false)
        private set
    var problem by mutableStateOf("")
        private set
    var loadingOlder by mutableStateOf(false)
        private set
    /** The approval or question just answered, until the Mac moves on. */
    var answered by mutableStateOf("")
        private set
    var notice by mutableStateOf("")
    val draft = Draft(link.notebook, "draft:${link.mac.base}:$id")

    val session get() = link.session(id)
    val outbox get() = link.outbox[id].orEmpty()

    suspend fun run() {
        val backoff = Backoff(1_000, 15_000)
        while (true) {
            try {
                if (!loaded) reload()
                problem = ""
                link.api.events("$root/messages/stream?after=${transcript.seq}").collect { event ->
                    backoff.reset()
                    val data = JSONObject(event.data)
                    when (event.name) {
                        "message" -> change(transcript.put(Message.parse(data)))
                        "removed" -> change(transcript.remove(data.str("id"), data.num("seq")))
                        "session" -> link.put(Session.parse(data))
                        "reset" -> reload()
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (e is Refused && e.code == 404) { problem = "This session is no longer on your Mac."; return }
                if (!loaded) problem = "Can’t load this chat. ${MacLink.sentence(e)}"
            }
            link.pause(backoff.take())
        }
    }

    private suspend fun reload() {
        val page = link.api.get("$root/messages?limit=40")
        change(Transcript(page.optJSONArray("messages").objects().map(Message::parse), page.flag("hasMore"), page.num("seq")))
        loaded = true
        // The page is the truth: what the Mac said yes to and does not show was something else, such as a command.
        link.editOutbox(id) { all -> all.filter { it.accepted.isEmpty() } }
    }

    private fun change(next: Transcript) {
        transcript = next
        if (outbox.any { it.arrived(next) }) link.editOutbox(id) { all -> all.filter { !it.arrived(next) } }
    }

    fun loadOlder() {
        val first = transcript.messages.firstOrNull() ?: return
        if (!transcript.hasMore || loadingOlder) return
        loadingOlder = true
        link.scope.launch {
            try {
                val page = link.api.get("$root/messages?limit=40&before=${enc(first.id)}")
                transcript = transcript.older(page.optJSONArray("messages").objects().map(Message::parse), page.flag("hasMore"))
            } catch (_: IOException) {
                // Scrolling up again tries again.
            } finally {
                loadingOlder = false
            }
        }
    }

    fun send(mode: String = "") {
        val text = draft.text.trim()
        if (text.isEmpty()) return
        val approval = session?.approval
        draft.set("")
        if (approval != null) decide(approval.id, "deny", text)
        else link.send(id, Outgoing(UUID.randomUUID().toString(), text, mode))
    }

    fun again(item: Outgoing) = link.send(id, item.copy(refusal = "", waiting = false))

    fun discard(item: Outgoing) {
        link.editOutbox(id) { all -> all.filter { it.id != item.id } }
        if (draft.text.isBlank()) draft.set(item.text)
    }

    fun unqueue(m: Message) {
        act("unqueue", json("messageId" to m.id))
        if (draft.text.isBlank()) draft.set(m.text)
    }

    fun stop() = act("stop")

    fun decide(approval: String, decision: String, note: String = "") =
        settle(approval, "approval", json("id" to approval, "decision" to decision, "message" to note.ifEmpty { null }))

    fun answer(ask: String, answers: List<JSONObject>) = settle(ask, "answer", json("id" to ask, "answers" to answers))
    fun dismiss(ask: String) = settle(ask, "answer", json("id" to ask, "dismiss" to true))

    private fun settle(item: String, what: String, body: JSONObject) {
        if (answered == item) return
        answered = item
        link.scope.launch {
            try {
                link.api.post("$root/$what", body)
            } catch (e: Refused) {
                if (e.code != 409) { answered = ""; notice = MacLink.sentence(e) } // 409: someone answered it on the Mac
            } catch (e: IOException) {
                answered = ""
                notice = MacLink.sentence(e)
            }
        }
    }

    private fun act(what: String, body: JSONObject = JSONObject()) = link.post(id, what, body) { notice = it }
}
