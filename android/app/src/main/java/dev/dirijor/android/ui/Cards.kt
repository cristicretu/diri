package dev.dirijor.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import dev.dirijor.android.model.Approval
import dev.dirijor.android.model.Ask
import dev.dirijor.android.model.json
import kotlinx.coroutines.delay
import org.json.JSONObject

@Composable
private fun Card(live: Boolean, top: Dp = 14.dp, content: @Composable ColumnScope.() -> Unit) {
    val shape = RoundedCornerShape(16.dp)
    Column(
        Modifier.fillMaxWidth().clip(shape).background(ink.surface3).border(1.dp, ink.borderStrong, shape).alpha(if (live) 1f else .45f)
            .semantics { liveRegion = LiveRegionMode.Polite }.padding(start = 14.dp, end = 14.dp, top = top, bottom = 14.dp),
        Arrangement.spacedBy(10.dp), content = content,
    )
}

@Composable
fun ApprovalCard(a: Approval, count: Int, waiting: Boolean, decide: (String) -> Unit) = Card(!waiting) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text(a.title.ifEmpty { "Allow this?" }, Modifier.weight(1f).semantics { heading() }, style = Type.label)
        if (count > 1) Text("1 of $count", style = Type.caption, color = ink.muted)
    }
    if (a.detail.isNotEmpty()) SelectionContainer {
        Text(
            a.detail,
            Modifier.fillMaxWidth().clip(RoundedCornerShape(10.dp)).background(ink.hover).heightIn(max = 160.dp).verticalScroll(rememberScrollState()).padding(12.dp),
            style = Type.code,
        )
    }
    if (a.reason.isNotEmpty()) Text(a.reason, style = Type.small, color = ink.secondary)
    Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(10.dp)) {
        Press("Deny", Weight.Plain, Modifier.weight(1f), !waiting) { decide("deny") }
        Press("Allow once", Weight.Filled, Modifier.weight(1f), !waiting) { decide("allow") }
    }
    if (a.ruleLabel.isNotEmpty()) {
        val label = if (a.ruleLabel.startsWith("always", true)) a.ruleLabel.replaceFirstChar { it.uppercase() } else "Always allow ${a.ruleLabel}"
        Press(label, Weight.Plain, Modifier.fillMaxWidth(), !waiting) { decide("always") }
    }
}

/** The answers so far. One question shows at a time; the last answer sends them all. */
@Stable
class AskState(val ask: Ask, private val submit: (List<JSONObject>) -> Unit) {
    var at by mutableIntStateOf(0)
        private set
    var picks by mutableStateOf(List(ask.questions.size) { emptySet<Int>() })
        private set
    private val own = Array(ask.questions.size) { "" }
    var moving by mutableStateOf(false)
        private set

    val question get() = ask.questions[at]
    val last get() = at == ask.questions.lastIndex

    fun pick(i: Int) {
        val now = picks[at]
        picks = picks.toMutableList().also { it[at] = if (!question.multiSelect) setOf(i) else if (i in now) now - i else now + i }
        own[at] = ""
        if (!question.multiSelect) moving = true
    }

    fun write(text: String) { own[at] = text; next() }
    fun back() { if (at > 0) at-- }

    fun next() {
        moving = false
        if (!last) { at++; return }
        submit(ask.questions.mapIndexed { i, q ->
            val labels = picks[i].sorted().map { q.options[it].label }
            // The Mac takes words or choices, so both together go as words.
            if (own[i].isEmpty()) json("question" to q.question, "labels" to labels)
            else json("question" to q.question, "labels" to emptyList<String>(), "text" to (if (q.multiSelect) labels + own[i] else listOf(own[i])).joinToString(", "))
        })
    }
}

@Composable
fun QuestionCard(state: AskState, waiting: Boolean, dismiss: () -> Unit) = Card(!waiting, 2.dp) {
    val q = state.question
    // Long enough to see which one was picked.
    if (state.moving) LaunchedEffect(state.at) { delay(200); state.next() }
    Row(verticalAlignment = Alignment.CenterVertically) {
        val place = if (state.ask.questions.size > 1) "${state.at + 1} of ${state.ask.questions.size}" else ""
        Text(listOf(q.header, place).filter { it.isNotEmpty() }.joinToString(" · "), Modifier.weight(1f), style = Type.caption, color = ink.muted)
        IconTap(Icons.close, "Dismiss question", ink.muted, 16.dp, !waiting, dismiss)
    }
    Text(q.question, Modifier.offset(y = (-6).dp).semantics { heading() }, style = Type.label)
    Column(Modifier.heightIn(max = 300.dp).verticalScroll(rememberScrollState()), Arrangement.spacedBy(6.dp)) {
        q.options.forEachIndexed { i, o ->
            val on = i in state.picks[state.at]
            val shape = RoundedCornerShape(12.dp)
            val choose = if (q.multiSelect) Modifier.toggleable(on, !waiting, Role.Checkbox) { state.pick(i) } else Modifier.selectable(on, !waiting && !state.moving, Role.RadioButton) { state.pick(i) }
            Row(
                Modifier.fillMaxWidth().clip(shape).background(if (on) ink.hover else androidx.compose.ui.graphics.Color.Transparent)
                    .border(1.dp, if (on) ink.text else ink.border, shape).then(choose).heightIn(min = 48.dp).padding(12.dp),
                Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
            ) {
                val mark = if (q.multiSelect) RoundedCornerShape(5.dp) else CircleShape
                Box(Modifier.size(18.dp).border(1.5.dp, if (on) ink.text else ink.borderStrong, mark).background(if (on) ink.text else androidx.compose.ui.graphics.Color.Transparent, mark), Alignment.Center) {
                    if (on) Glyph(Icons.check, ink.surface1, 12.dp)
                }
                Column(Modifier.weight(1f)) {
                    Text(o.label, style = Type.row)
                    if (o.description.isNotEmpty()) Text(o.description, style = Type.small, color = ink.muted)
                }
            }
        }
    }
    if (state.at > 0 || q.multiSelect) Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(10.dp)) {
        if (state.at > 0) Press("Back", Weight.Plain, Modifier.weight(1f), !waiting) { state.back() }
        if (q.multiSelect) Press(if (state.last) "Submit" else "Next", Weight.Filled, Modifier.weight(1f), !waiting && state.picks[state.at].isNotEmpty()) { state.next() }
    }
}
