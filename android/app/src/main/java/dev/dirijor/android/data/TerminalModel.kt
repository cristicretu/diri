package dev.dirijor.android.data

import android.util.Base64
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import dev.dirijor.android.model.Grid
import dev.dirijor.android.model.Line
import dev.dirijor.android.model.int
import dev.dirijor.android.model.json
import dev.dirijor.android.net.Backoff
import dev.dirijor.android.net.Refused
import dev.dirijor.android.net.enc
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject
import java.io.IOException
import java.util.UUID

/** A terminal on the Mac, as rows of cells, plus the lines that scrolled away. */
class TerminalModel(private val link: MacLink, val id: String) {
    private val root = "/api/session/${enc(id)}"
    private val typing = Mutex()

    var grid by mutableStateOf<Grid?>(null)
        private set
    /** Lines above the screen, by their place in the whole history. */
    val history = mutableStateMapOf<Int, Line>()
    private val asked = HashSet<Int>()
    var live by mutableStateOf(false)
        private set
    var ended by mutableStateOf(false)
        private set
    var refusal by mutableStateOf("")
        private set
    var notice by mutableStateOf("")
    val draft = Draft(link.notebook, "draft:${link.mac.base}:$id")
    val session get() = link.session(id)

    suspend fun run() {
        val backoff = Backoff(250, 4_000)
        while (true) {
            try {
                link.api.events("$root/stream").collect { event ->
                    when (event.name) {
                        "snapshot" -> { show(Grid.snapshot(JSONObject(event.data))); live = true; ended = false; refusal = ""; backoff.reset() }
                        "diff" -> grid?.let { show(it.apply(JSONObject(event.data))) }
                        "exit" -> ended = true
                    }
                }
            } catch (e: CancellationException) {
                live = false
                throw e
            } catch (e: Exception) {
                if (e is Refused && e.code == 404) { refusal = "This session is no longer on your Mac."; return }
                refusal = (e as? Refused)?.let(MacLink::sentence).orEmpty()
            }
            live = false
            if (ended) return
            link.pause(if (refusal.isEmpty()) backoff.take() else 4_000)
        }
    }

    private fun show(next: Grid) {
        val was = grid
        // Fewer lines than before means the screen was cleared; a new width means they all broke differently.
        if (was != null && (next.historySize < was.historySize || next.cols != was.cols)) { history.clear(); asked.clear() }
        grid = next
    }

    /** Fetches the stretch of history around [line], once. */
    fun need(line: Int) {
        val g = grid ?: return
        val page = line / PAGE
        if (line in history || !asked.add(page)) return
        link.scope.launch {
            try {
                val end = minOf((page + 1) * PAGE, g.historySize)
                val o = link.api.get("$root/history?before=$end&limit=${end - page * PAGE}")
                val start = o.int("start")
                if (page in asked) Grid.lines(o.optJSONArray("lines"), g.palette).forEachIndexed { i, l -> history[start + i] = l }
                // The last page still grows, so it may be asked for again.
                if (end % PAGE != 0) asked.remove(page)
            } catch (_: IOException) {
                asked.remove(page)
            }
        }
    }

    fun send() {
        val text = draft.text
        if (text.isEmpty()) { key("enter"); return }
        draft.set("")
        val body = json("text" to text, "submit" to true, "id" to UUID.randomUUID().toString())
        order({ if (draft.text.isEmpty()) draft.set(text) }) { link.api.post("$root/send", body, 30_000) }
    }

    fun key(name: String) = order { link.api.post("$root/key", json("key" to name)) }

    fun type(text: String) {
        val data = Base64.encodeToString(text.toByteArray(), Base64.NO_WRAP)
        order { link.api.post("$root/input", json("data" to data, "id" to UUID.randomUUID().toString())) }
    }

    fun scroll(lines: Int, col: Int, row: Int) =
        order { link.api.post("$root/scroll", json("up" to (lines > 0), "lines" to kotlin.math.abs(lines).coerceIn(1, 60), "col" to col, "row" to row)) }

    suspend fun resize(cols: Int, rows: Int) = runCatchingIo { link.api.post("$root/resize", json("cols" to cols.coerceIn(20, 500), "rows" to rows.coerceIn(8, 300))) }
    suspend fun refit() = runCatchingIo { link.api.post("$root/refit") }

    suspend fun text(): String = try { link.api.get("$root/screen").optString("text") } catch (e: IOException) { notice = MacLink.sentence(e); "" }

    private suspend fun runCatchingIo(work: suspend () -> Unit) { try { work() } catch (e: IOException) { notice = MacLink.sentence(e) } }

    /** Keys reach the terminal in the order they were pressed. */
    private fun order(failed: () -> Unit = {}, work: suspend () -> Unit) {
        link.scope.launch { typing.withLock { try { work() } catch (e: IOException) { failed(); notice = MacLink.sentence(e) } } }
    }

    private companion object { const val PAGE = 200 }
}
