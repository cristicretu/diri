package dev.dirijor.android.model

import org.json.JSONObject

/** The loaded part of a chat. Every change makes a new one. */
data class Transcript(val messages: List<Message> = emptyList(), val hasMore: Boolean = false, val seq: Long = 0) {
    fun put(m: Message): Transcript {
        val at = messages.indexOfLast { it.id == m.id }
        val next = if (at < 0) messages + m else messages.toMutableList().also { it[at] = m }
        return copy(messages = next, seq = maxOf(seq, m.seq))
    }

    fun remove(id: String, seq: Long) = copy(messages = messages.filter { it.id != id }, seq = maxOf(this.seq, seq))

    fun older(page: List<Message>, more: Boolean): Transcript {
        val have = messages.mapTo(HashSet()) { it.id }
        return copy(messages = page.filter { it.id !in have } + messages, hasMore = more)
    }
}

/** A message on its way to the Mac. The id stays the same on every try, so it arrives once. */
data class Outgoing(
    val id: String,
    val text: String,
    val mode: String = "",
    val refusal: String = "",
    val waiting: Boolean = false,
    /** What the Mac calls it, once it said yes. */
    val accepted: String = "",
) {
    fun arrived(t: Transcript): Boolean = t.messages.any { it.id == id || it.id == accepted }

    fun toJson() = json("id" to id, "text" to text, "mode" to mode, "refusal" to refusal)

    companion object {
        /** Whatever was under way when the app ended counts as waiting. */
        fun parse(o: JSONObject) = Outgoing(o.str("id"), o.str("text"), o.str("mode"), o.str("refusal"), waiting = o.str("refusal").isEmpty())
    }
}
