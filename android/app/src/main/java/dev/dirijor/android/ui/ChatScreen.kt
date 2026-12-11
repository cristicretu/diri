package dev.dirijor.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import dev.dirijor.android.data.ChatModel
import dev.dirijor.android.data.Connection
import dev.dirijor.android.data.MacLink
import dev.dirijor.android.model.Asked
import dev.dirijor.android.model.Attention
import dev.dirijor.android.model.Message
import dev.dirijor.android.model.Outgoing
import dev.dirijor.android.model.Session
import dev.dirijor.android.model.Step
import dev.dirijor.android.model.duration
import dev.dirijor.android.text.Block
import dev.dirijor.android.text.Markdown
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** One thing in the chat. A turn is several, so a long reply scrolls and redraws in pieces. */
private sealed interface Entry {
    val key: String

    data class Bubble(val m: Message) : Entry { override val key get() = m.id }
    data class Head(val m: Message, val open: Boolean) : Entry { override val key get() = "${m.id}/head" }
    data class Steps(val id: String, val steps: List<Step>) : Entry { override val key get() = "$id/steps" }
    data class Text(val id: String, val at: Int, val block: Block) : Entry { override val key get() = "$id/$at" }
    data class Answers(val id: String, val asked: List<Asked>) : Entry { override val key get() = "$id/asked" }
    data class Failure(val id: String, val words: String) : Entry { override val key get() = "$id/error" }
    data class Unsent(val o: Outgoing) : Entry { override val key get() = "out/${o.id}" }
}

private class Pieces {
    private val cache = HashMap<String, Pair<String, List<Block>>>()

    fun blocks(m: Message): List<Block> {
        cache[m.id]?.let { (text, blocks) -> if (text == m.text) return blocks }
        return Markdown.parse(m.text).also { cache[m.id] = m.text to it }
    }

    fun entries(messages: List<Message>, outbox: List<Outgoing>, opened: Map<String, Boolean>): List<Entry> = buildList {
        for (m in messages) {
            if (m.fromUser) { add(Entry.Bubble(m)); continue }
            val open = opened[m.id]
            add(Entry.Head(m, open ?: m.streaming))
            // While it works the latest steps tell enough; a tap brings them all.
            if (m.steps.isNotEmpty() && (open ?: m.streaming)) add(Entry.Steps(m.id, if (open == null) m.steps.takeLast(5) else m.steps))
            if (m.asked.isNotEmpty()) add(Entry.Answers(m.id, m.asked))
            blocks(m).forEachIndexed { i, b -> add(Entry.Text(m.id, i, b)) }
            if (m.error.isNotEmpty()) add(Entry.Failure(m.id, m.error))
        }
        outbox.forEach { add(Entry.Unsent(it)) }
    }
}

@Composable
fun ChatScreen(link: MacLink, id: String, say: (String) -> Unit, back: () -> Unit, go: (Screen) -> Unit) {
    val chat = remember(link, id) { link.chat(id) }
    val session = chat.session
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(chat) { lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) { chat.run() } }
    LaunchedEffect(chat.notice) { if (chat.notice.isNotEmpty()) { say(chat.notice); chat.notice = "" } }
    val unread = session?.attention == Attention.Unread
    LaunchedEffect(unread, session?.updatedAt) { if (unread) lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) { link.post(id, "seen") } }

    val pieces = remember(chat) { Pieces() }
    val opened = remember(chat) { mutableStateMapOf<String, Boolean>() }
    val entries = remember(chat.transcript, chat.outbox, opened.toMap()) { pieces.entries(chat.transcript.messages, chat.outbox, opened).asReversed() }
    val list = rememberLazyListState()
    var following by remember(chat) { mutableStateOf(true) }
    LaunchedEffect(list) {
        snapshotFlow { list.isScrollInProgress to (list.firstVisibleItemIndex == 0 && list.firstVisibleItemScrollOffset < 60) }
            .collect { (moving, atEnd) -> if (moving || atEnd) following = atEnd }
    }
    // What arrives at the end pushes the view along, unless someone is reading further up.
    var drawn by remember(chat) { mutableStateOf<List<Entry>?>(null) }
    SideEffect { if (drawn !== entries) { if (following) list.requestScrollToItem(0); drawn = entries } }
    val nearTop by remember { derivedStateOf { list.layoutInfo.let { (it.visibleItemsInfo.lastOrNull()?.index ?: 0) >= it.totalItemsCount - 6 } } }
    LaunchedEffect(nearTop, chat.transcript.messages.firstOrNull()?.id) { if (nearTop && chat.loaded) chat.loadOlder() }
    val scope = rememberCoroutineScope()

    Column(Modifier.fillMaxSize().background(ink.surface1)) {
        SessionBar(link, session, say, back, go)
        ConnectionLine(link, go)
        Box(Modifier.weight(1f).fillMaxWidth()) {
            LazyColumn(
                Modifier.align(Alignment.TopCenter).widthIn(max = COLUMN).fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal)),
                list, PaddingValues(16.dp), reverseLayout = true, verticalArrangement = Arrangement.spacedBy(10.dp, Alignment.Top),
            ) {
                items(entries, { it.key }, { it::class }) { entry ->
                    when (entry) {
                        is Entry.Bubble -> Bubble(entry.m, chat)
                        is Entry.Head -> Head(entry.m, entry.open, session) { opened[entry.m.id] = !entry.open }
                        is Entry.Steps -> Steps(entry.steps)
                        is Entry.Text -> Prose(entry.block)
                        is Entry.Answers -> Column(verticalArrangement = Arrangement.spacedBy(8.dp)) { entry.asked.forEach { Answer(it) } }
                        is Entry.Failure -> Text(entry.words, style = Type.small, color = ink.failed)
                        is Entry.Unsent -> Unsent(entry.o, link.mac.name, chat)
                    }
                }
                if (chat.loadingOlder) item("older") { Box(Modifier.fillMaxWidth().padding(8.dp), Alignment.Center) { Working() } }
            }
            when {
                chat.problem.isNotEmpty() && chat.transcript.messages.isEmpty() -> Empty(chat.problem, Modifier.align(Alignment.Center))
                !chat.loaded && link.connection != Connection.Lost -> Working(size = 20.dp, modifier = Modifier.align(Alignment.Center))
                chat.loaded && entries.isEmpty() -> Empty("No messages yet", Modifier.align(Alignment.Center))
            }
            if (!following) Row(
                Modifier.align(Alignment.BottomCenter).padding(bottom = 8.dp).clip(RoundedCornerShape(24.dp)).background(ink.surface3).border(1.dp, ink.borderStrong, RoundedCornerShape(24.dp))
                    .clickable(role = Role.Button) { following = true; scope.launch { list.animateScrollToItem(0) } }.heightIn(min = 44.dp).padding(horizontal = 16.dp),
                Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
            ) {
                Glyph(Icons.arrowDown, ink.secondary, 16.dp)
                Text("Latest", style = Type.small, color = ink.secondary)
            }
        }
        Foot(chat, session) { following = true }
    }
}

/** Where this is, what changed, and what can be done with it. */
@Composable
fun SessionBar(link: MacLink, s: Session?, say: (String) -> Unit, back: () -> Unit, go: (Screen) -> Unit, more: @Composable (done: () -> Unit) -> Unit = {}) {
    var open by remember { mutableStateOf(false) }
    var asking by remember { mutableStateOf(false) }
    val project = s?.let { link.project(it.projectId) }?.takeIf { it.id != "none" }
    TopBar({
        Column(Modifier.weight(1f).padding(vertical = 6.dp)) {
            Row { BarTitle(s?.title?.ifBlank { agentName(s.kind) } ?: "Session") }
            if (project != null) Text(project.name, style = Type.caption, color = ink.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }, back) {
        if (s != null) {
            if (project != null || s.branch.isNotEmpty()) IconTap(Icons.folder, "Changes") { go(Screen.Changes(s.id)) }
            Box {
                IconTap(Icons.dots, "Session options") { open = true }
                DropdownMenu(open, { open = false }, containerColor = ink.surface3) {
                    more { open = false }
                    SessionActions(link, s, say, { open = false }) { asking = true }
                }
            }
        }
    }
    if (asking && s != null) CloseDialog({ asking = false }) { link.post(s.id, "kill", failed = say) }
}

@Composable
private fun Foot(chat: ChatModel, session: Session?, follow: () -> Unit) {
    val approval = session?.approval
    val ask = session?.ask
    val answers = remember(ask) { ask?.let { a -> AskState(a) { chat.answer(a.id, it) } } }
    var menu by remember { mutableStateOf(false) }
    val busy = session?.busy == true || session?.asking == true
    // A phone on its side has no room for a tall card above the keyboard.
    val room = with(androidx.compose.ui.platform.LocalDensity.current) { LocalWindowInfo.current.containerSize.height.toDp() }
    Column(Modifier.fillMaxWidth().windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom + WindowInsetsSides.Horizontal)), horizontalAlignment = Alignment.CenterHorizontally) {
        Column(Modifier.widthIn(max = COLUMN).padding(start = 12.dp, end = 12.dp, bottom = 8.dp), Arrangement.spacedBy(8.dp)) {
            if (approval != null || answers != null) Box(Modifier.heightIn(max = room * .55f).verticalScroll(rememberScrollState())) {
                if (approval != null) ApprovalCard(approval, session.approvalCount, chat.answered == approval.id) { chat.decide(approval.id, it) }
                else if (answers != null) QuestionCard(answers, chat.answered == answers.ask.id) { chat.dismiss(answers.ask.id) }
            }
            Composer(
                chat.draft,
                when {
                    approval != null -> "Reply to deny with a note"
                    ask != null -> "Type your own answer…"
                    busy -> "Queue a follow-up…"
                    else -> "Message…"
                },
            ) {
                Text(session?.modelLabel.orEmpty(), Modifier.weight(1f).padding(start = 8.dp), style = Type.caption, color = ink.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
                val has = chat.draft.text.isNotBlank()
                val send = { mode: String ->
                    follow()
                    if (ask != null && answers != null && approval == null) { val words = chat.draft.text.trim(); chat.draft.set(""); answers.write(words) } else chat.send(mode)
                }
                if (busy && has) Box {
                    RoundAction(Icons.arrowUp, if (approval != null) "Deny with this note" else if (ask != null) "Answer" else "Queue",
                        onHold = if (approval == null && ask == null) ({ menu = true }) else null, onHoldLabel = "When to send") { send("") }
                    DropdownMenu(menu, { menu = false }, containerColor = ink.surface3) {
                        MenuRow("Queue", "Send when this turn ends") { menu = false; send("queue") }
                        MenuRow("Steer", "Send now, into this turn") { menu = false; send("steer") }
                    }
                }
                if (busy) RoundAction(null, "Stop") { chat.stop() }
                else RoundAction(Icons.arrowUp, "Send", has) { send("") }
            }
        }
    }
}

@Composable
private fun Bubble(m: Message, chat: ChatModel) {
    Column(Modifier.fillMaxWidth().padding(top = 10.dp), Arrangement.spacedBy(2.dp), Alignment.End) {
        Words(m.text, m.attachments, if (m.queued) .6f else 1f)
        if (m.queued) Row(verticalAlignment = Alignment.CenterVertically) {
            Text("Queued", style = Type.caption, color = ink.muted)
            TextButton({ chat.unqueue(m) }) { Text("Remove", style = Type.caption, color = ink.secondary) }
        }
    }
}

@Composable
private fun Words(text: String, attachments: List<String> = emptyList(), alpha: Float = 1f) {
    Box(Modifier.fillMaxWidth(), Alignment.CenterEnd) {
        Column(Modifier.padding(start = 56.dp).alpha(alpha).clip(RoundedCornerShape(18.dp)).background(ink.hover).padding(horizontal = 14.dp, vertical = 10.dp), Arrangement.spacedBy(4.dp)) {
            attachments.forEach { Text(it.ifEmpty { "Attachment" }, style = Type.caption, color = ink.muted) }
            if (text.isNotEmpty()) SelectionContainer { Text(text, style = Type.body) }
        }
    }
}

@Composable
private fun Unsent(o: Outgoing, mac: String, chat: ChatModel) {
    val failed = o.refusal.isNotEmpty()
    Column(Modifier.fillMaxWidth().padding(top = 10.dp), horizontalAlignment = Alignment.End) {
        Words(o.text, alpha = if (failed) 1f else .6f)
        if (failed) Text(o.refusal, Modifier.padding(top = 6.dp, start = 56.dp), style = Type.caption, color = ink.failed)
        if (failed || o.waiting) Row(verticalAlignment = Alignment.CenterVertically) {
            if (o.waiting) Text("Waiting for $mac", style = Type.caption, color = ink.muted)
            TextButton({ chat.discard(o) }) { Text("Remove", style = Type.caption, color = ink.secondary) }
            if (failed) TextButton({ chat.again(o) }) { Text("Send again", style = Type.caption, color = ink.text) }
        }
    }
}

@Composable
private fun Head(m: Message, open: Boolean, session: Session?, toggle: () -> Unit) {
    var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
    if (m.streaming) LaunchedEffect(m.id) { while (true) { now = System.currentTimeMillis(); delay(1_000) } }
    val steps = m.steps.size.let { if (it == 0) "" else if (it == 1) "1 step" else "$it steps" }
    val words = if (m.streaming) {
        val what = session?.activity?.takeIf { session.busy }.orEmpty().ifEmpty { if (session?.asking == true) "Waiting for you" else "Working" }
        listOf(what, if (m.startedAt > 0) duration((now - m.startedAt).coerceAtLeast(0) / 1000) else "")
    } else listOf(if (m.workedSeconds > 0) "Worked for ${duration(m.workedSeconds)}" else if (m.steps.isEmpty()) agentName(session?.kind.orEmpty()) else "", steps)
    Row(
        Modifier.padding(top = 10.dp).clip(RoundedCornerShape(10.dp))
            .let { if (m.steps.isEmpty()) it else it.clickable(onClickLabel = if (open) "Hide steps" else "Show steps", role = Role.Button, onClick = toggle).semantics { stateDescription = if (open) "Steps shown" else "Steps hidden" } }
            .heightIn(min = if (m.steps.isEmpty()) 28.dp else 44.dp).padding(end = 8.dp),
        Arrangement.spacedBy(9.dp), Alignment.CenterVertically,
    ) {
        AgentMark(session?.kind.orEmpty(), 18.dp)
        Text(words.filter { it.isNotEmpty() }.joinToString(" · "), Modifier.weight(1f, false), style = Type.small, color = ink.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
        if (m.streaming && session?.asking != true) Working(ink.muted, 12.dp)
        if (m.steps.isNotEmpty()) Glyph(Icons.chevronRight, ink.muted, 14.dp, modifier = Modifier.rotate(if (open) 90f else 0f))
    }
}

@Composable
private fun Steps(steps: List<Step>) {
    Column(Modifier.padding(start = 2.dp), Arrangement.spacedBy(8.dp)) {
        steps.forEach { s ->
            Row(Modifier.semantics(mergeDescendants = true) { if (s.failed) stateDescription = "Failed" else if (s.running) stateDescription = "Running" }, Arrangement.spacedBy(11.dp), Alignment.CenterVertically) {
                if (s.running) Box(Modifier.size(15.dp), Alignment.Center) { Working(ink.muted, 11.dp) }
                else Glyph(when (s.kind) { "read" -> Icons.file; "edit" -> Icons.edit; "command" -> Icons.terminal; "search" -> Icons.search; else -> Icons.check }, if (s.failed) ink.failed else ink.muted, 15.dp)
                Text(s.label, style = Type.small, color = if (s.failed) ink.failed else ink.secondary, maxLines = 2, overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

@Composable
private fun Answer(a: Asked) = Column {
    Text(a.question, style = Type.small, color = ink.muted)
    Text(a.answer.ifEmpty { if (a.denied) "Denied" else "Dismissed" }, style = Type.body, color = if (a.denied) ink.failed else ink.text)
}
