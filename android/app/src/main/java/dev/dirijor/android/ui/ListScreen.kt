package dev.dirijor.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.asPaddingValues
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
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.dirijor.android.data.AppModel
import dev.dirijor.android.data.Connection
import dev.dirijor.android.data.Mac
import dev.dirijor.android.data.MacLink
import dev.dirijor.android.model.Attention
import dev.dirijor.android.model.Folder
import dev.dirijor.android.model.Sidebar
import kotlinx.coroutines.delay

private const val FEW = 6

@Composable
fun ListScreen(app: AppModel, link: MacLink, say: (String) -> Unit, go: (Screen) -> Unit) {
    val tree = remember(link.list) { Sidebar.build(link.list) }
    var closed by rememberSaveable { mutableStateOf(app.notebook["closed"].split('\n').filter { it.isNotEmpty() }) }
    var full by rememberSaveable { mutableStateOf(listOf<String>()) }
    var shelf by rememberSaveable { mutableStateOf(false) }
    var shelved by rememberSaveable { mutableIntStateOf(10) }
    val now = rememberNow()
    fun toggle(id: String) { closed = if (id in closed) closed - id else closed + id; app.notebook["closed"] = closed.joinToString("\n") }

    Column(Modifier.fillMaxSize().background(ink.surface1)) {
        TopBar({ MacTitle(app, link, go) }) {
            IconTap(Icons.search, "Search") { go(Screen.Search) }
            IconTap(Icons.plus, "New session", ink.text, 22.dp) { go(Screen.New("")) }
        }
        ConnectionLine(link, go)
        Box(Modifier.fillMaxSize(), Alignment.TopCenter) {
            when {
                !link.loaded && link.connection == Connection.Connecting -> Working(size = 20.dp, modifier = Modifier.align(Alignment.Center))
                link.loaded && link.list.sessions.isEmpty() -> Empty("No sessions yet", Modifier.align(Alignment.Center)) {
                    Press("New session", Weight.Filled) { go(Screen.New("")) }
                }
            }
            LazyColumn(
                Modifier.widthIn(max = COLUMN).fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal)),
                contentPadding = WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom).asPaddingValues(),
            ) {
                tree.pinned.forEach { node ->
                    item("pin:${node.session.id}", "row") { SessionRow(link, node.session, now, node.depth, say = say) { go(Screen.open(node.session)) } }
                }
                tree.folders.forEach { folder ->
                    val id = folder.project.id
                    val isOpen = id !in closed
                    item("folder:$id", "folder") { FolderRow(folder, isOpen, { toggle(id) }) { go(Screen.New(id)) } }
                    if (isOpen) {
                        val all = id in full || folder.nodes.size <= FEW + 1
                        (if (all) folder.nodes else folder.nodes.take(FEW)).forEach { node ->
                            item(node.session.id, "row") { SessionRow(link, node.session, now, node.depth, say = say) { go(Screen.open(node.session)) } }
                        }
                        if (folder.nodes.size > FEW + 1) item("more:$id", "more") {
                            Quiet(if (all) "Show less" else "Show ${folder.nodes.size - FEW} more") { full = if (all) full - id else full + id }
                        }
                    }
                }
                if (tree.settled.isNotEmpty()) {
                    item("settled") {
                        Row(
                            Modifier.padding(top = 16.dp).fillMaxWidth().clickable(role = Role.Button) { shelf = !shelf }
                                .semantics { heading(); stateDescription = if (shelf) "Open" else "Closed" }
                                .heightIn(min = 48.dp).padding(horizontal = 16.dp),
                            Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
                        ) {
                            Text("Settled", style = Type.small, color = ink.secondary)
                            Text("${tree.settled.size}", Modifier.weight(1f), style = Type.small, color = ink.muted)
                            Glyph(Icons.chevronRight, ink.muted, 16.dp, modifier = Modifier.rotate(if (shelf) 90f else 0f))
                        }
                    }
                    if (shelf) {
                        tree.settled.take(shelved).forEach { s -> item("settled:${s.id}", "row") { SessionRow(link, s, now, say = say) { go(Screen.open(s)) } } }
                        if (tree.settled.size > shelved) item("settled:more") { Quiet("Show ${minOf(25, tree.settled.size - shelved)} more") { shelved += 25 } }
                    }
                }
            }
        }
    }
}

@Composable
private fun FolderRow(folder: Folder, open: Boolean, toggle: () -> Unit, new: () -> Unit) {
    Row(
        Modifier.padding(top = 12.dp).fillMaxWidth().clickable(onClickLabel = if (open) "Close folder" else "Open folder", role = Role.Button, onClick = toggle)
            .semantics(mergeDescendants = true) { heading(); stateDescription = if (open) "Open" else "Closed, ${folder.nodes.size} sessions" }
            .heightIn(min = 48.dp).padding(start = 16.dp, end = 4.dp),
        Arrangement.spacedBy(10.dp), Alignment.CenterVertically,
    ) {
        if (folder.project.id == "none") Glyph(Icons.folder, ink.muted, 18.dp) else Tile(folder.project.name)
        Row(Modifier.weight(1f), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
            Text(folder.project.name, Modifier.weight(1f, false), style = Type.label, color = ink.secondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Glyph(Icons.chevronRight, ink.muted, 14.dp, modifier = Modifier.rotate(if (open) 90f else 0f))
        }
        if (!open) {
            when (folder.loudest) {
                Attention.NeedsYou -> Dot(ink.waiting)
                Attention.Failed -> Dot(ink.failed)
                Attention.Working -> Working()
                Attention.Unread -> Dot(ink.running)
                Attention.None -> {}
            }
            Text("${folder.nodes.size}", style = Type.caption, color = ink.muted)
        }
        if (folder.project.id == "none") Spacer(Modifier.size(if (open) 0.dp else 12.dp))
        else IconTap(Icons.plus, "New session in ${folder.project.name}", ink.muted, 18.dp, onClick = new)
    }
}

@Composable
fun Tile(name: String) = Box(Modifier.size(20.dp).clip(RoundedCornerShape(5.dp)).background(ink.tile), Alignment.Center) {
    // Part of a mark, so it keeps its size when text grows.
    val size = with(LocalDensity.current) { 11.dp.toSp() }
    Text(name.trim().take(1).uppercase(), Modifier.clearAndSetSemantics {}, style = Type.caption.copy(fontSize = size, lineHeight = size), color = ink.secondary)
}

@Composable
private fun Quiet(text: String, onClick: () -> Unit) =
    Box(Modifier.fillMaxWidth().clickable(role = Role.Button, onClick = onClick).heightIn(min = 48.dp).padding(start = 46.dp), Alignment.CenterStart) {
        Text(text, style = Type.small, color = ink.muted)
    }

/** The Mac's name, and the way to another one. */
@Composable
private fun MacTitle(app: AppModel, link: MacLink, go: (Screen) -> Unit) {
    var open by remember { mutableStateOf(false) }
    var leaving by remember { mutableStateOf<Mac?>(null) }
    Box {
        Row(
            Modifier.clip(RoundedCornerShape(10.dp)).clickable(onClickLabel = "Macs", role = Role.Button) { open = true }.heightIn(min = 48.dp).padding(horizontal = 4.dp),
            Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
        ) {
            BarTitle(app.label(link.mac))
            Glyph(Icons.chevronDown, ink.muted, 16.dp)
        }
        DropdownMenu(open, { open = false }, containerColor = ink.surface3) {
            app.macs.forEachIndexed { i, mac -> MenuRow(app.label(mac), checked = i == 0) { open = false; if (i > 0) app.use(mac) } }
            HorizontalDivider(color = ink.border)
            MenuRow("Connect another Mac") { open = false; go(Screen.Connect) }
            MenuRow("Forget ${app.label(link.mac)}", danger = true) { open = false; leaving = link.mac }
        }
    }
    leaving?.let { mac ->
        AlertDialog(
            onDismissRequest = { leaving = null },
            containerColor = ink.surface3,
            title = { Text("Forget ${app.label(mac)}?", style = Type.bar) },
            text = { Text("You will need its pairing code to connect again.", style = Type.body, color = ink.secondary) },
            confirmButton = { TextButton({ leaving = null; app.forget(mac) }) { Text("Forget", color = ink.failed) } },
            dismissButton = { TextButton({ leaving = null }) { Text("Cancel") } },
        )
    }
}

/** Only there when something is wrong. */
@Composable
fun ConnectionLine(link: MacLink, go: (Screen) -> Unit) {
    if (link.connection != Connection.Lost) return
    val turnedAway = link.problem.isNotEmpty()
    Row(Modifier.fillMaxWidth().background(ink.surface2).heightIn(min = 48.dp).padding(start = 16.dp, end = 8.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        Text(link.problem.ifEmpty { "Can’t reach ${link.mac.name}. Trying again…" }, Modifier.weight(1f).padding(vertical = 8.dp), style = Type.small, color = ink.failed)
        TextButton({ if (turnedAway) go(Screen.Connect) else link.kick() }) { Text(if (turnedAway) "Connect" else "Try now", color = ink.text) }
    }
}

/** The time for ages in a list, moved on once a minute while someone looks. */
@Composable
fun rememberNow(): Long {
    var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
    LaunchedEffect(Unit) { while (true) { now = System.currentTimeMillis(); delay(60_000) } }
    return now
}
