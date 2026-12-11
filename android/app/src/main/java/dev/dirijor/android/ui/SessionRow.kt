package dev.dirijor.android.ui

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.dp
import dev.dirijor.android.data.MacLink
import dev.dirijor.android.model.Attention
import dev.dirijor.android.model.Session
import dev.dirijor.android.model.Surface
import dev.dirijor.android.model.age
import dev.dirijor.android.model.json

@OptIn(ExperimentalFoundationApi::class)
@Composable
fun SessionRow(link: MacLink, s: Session, now: Long, depth: Int = 0, where: String = "", say: (String) -> Unit = {}, menu: Boolean = true, onOpen: () -> Unit) {
    var open by remember { mutableStateOf(false) }
    var asking by remember { mutableStateOf(false) }
    val name = s.title.ifBlank { agentName(s.kind) }
    val signal = attentionWords(s)
    Box {
        Row(
            Modifier.fillMaxWidth()
                .combinedClickable(onLongClick = if (menu) ({ open = true }) else null, onLongClickLabel = "Session options", role = Role.Button, onClick = onOpen)
                .semantics(mergeDescendants = true) { stateDescription = signal }
                .heightIn(min = 52.dp)
                .padding(start = 16.dp + 22.dp * depth, end = 16.dp, top = 8.dp, bottom = 8.dp),
            Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
        ) {
            if (s.surface == Surface.Note) Glyph(Icons.file, ink.secondary, 18.dp) else AgentMark(s.kind, 18.dp)
            Text(name, Modifier.weight(1f), style = Type.row, maxLines = 1, overflow = TextOverflow.Ellipsis,
                color = if (s.settled) ink.secondary else ink.text)
            if (where.isNotEmpty()) Text(where, Modifier.widthIn(max = 120.dp), style = Type.caption, color = ink.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Signal(s, now)
        }
        DropdownMenu(open, { open = false }, offset = DpOffset(16.dp, 0.dp), containerColor = ink.surface3) {
            SessionActions(link, s, say, { open = false }) { asking = true }
        }
    }
    if (asking) CloseDialog({ asking = false }) { link.post(s.id, "kill", failed = say) }
}

/** What can be done with a session from the list and from its own bar. */
@Composable
fun SessionActions(link: MacLink, s: Session, say: (String) -> Unit, done: () -> Unit, confirm: () -> Unit) {
    if (s.surface == Surface.Chat && (s.busy || s.asking)) MenuRow("Stop") { done(); link.post(s.id, "stop", failed = say) }
    MenuRow(if (s.settled) "Move back to list" else "Settle") { done(); link.post(s.id, "settle", json("settled" to !s.settled), say) }
    MenuRow("Close session", danger = true) { done(); if (s.busy || s.asking) confirm() else link.post(s.id, "kill", failed = say) }
}

@Composable
fun CloseDialog(dismiss: () -> Unit, close: () -> Unit) = AlertDialog(
    onDismissRequest = dismiss,
    containerColor = ink.surface3,
    title = { Text("Close this session?", style = Type.bar) },
    text = { Text("It is still working and will be stopped.", style = Type.body, color = ink.secondary) },
    confirmButton = { TextButton({ dismiss(); close() }) { Text("Close session", color = ink.failed) } },
    dismissButton = { TextButton(dismiss) { Text("Cancel") } },
)

private fun attentionWords(s: Session) = when (s.attention) {
    Attention.NeedsYou -> "Needs you"
    Attention.Failed -> "Failed"
    Attention.Working -> "Working"
    Attention.Unread -> "New reply"
    Attention.None -> ""
}

@Composable
private fun Signal(s: Session, now: Long) {
    when (s.attention) {
        Attention.NeedsYou -> Text("Needs you", style = Type.caption, color = ink.waiting)
        Attention.Failed -> Dot(ink.failed)
        Attention.Working -> Working()
        Attention.Unread -> Dot(ink.running)
        Attention.None -> age(s.updatedAt, now).let { if (it.isNotEmpty()) Text(it, style = Type.caption, color = ink.muted) }
    }
}
