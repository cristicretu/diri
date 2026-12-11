package dev.dirijor.android.net

data class ServerEvent(val name: String, val data: String)

/** Server-sent events, a line at a time. Comments are the Mac's heartbeat. */
class SseParser {
    private var name = ""
    private val data = StringBuilder()
    private var any = false

    /** The finished event when [line] ends one. */
    fun line(line: String): ServerEvent? {
        if (line.isEmpty()) {
            val out = if (any) ServerEvent(name.ifEmpty { "message" }, data.toString()) else null
            name = ""; data.setLength(0); any = false
            return out
        }
        if (line[0] == ':') return null
        val colon = line.indexOf(':')
        val field = if (colon < 0) line else line.substring(0, colon)
        val value = if (colon < 0) "" else line.substring(colon + 1).removePrefix(" ")
        when (field) {
            "event" -> name = value
            "data" -> {
                if (any) data.append('\n')
                data.append(value)
                any = true
            }
        }
        return null
    }
}

/** Waits that double up to a ceiling, and start over after a good connection. */
class Backoff(private val first: Long, private val most: Long) {
    private var next = first
    fun reset() { next = first }
    fun take(): Long = next.also { next = minOf(most, next * 2) }
}
