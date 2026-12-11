package dev.dirijor.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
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
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.dirijor.android.data.AppModel
import dev.dirijor.android.data.Connection
import dev.dirijor.android.data.Draft
import dev.dirijor.android.data.MacLink
import dev.dirijor.android.model.ModelList
import dev.dirijor.android.model.Project
import dev.dirijor.android.model.Session
import dev.dirijor.android.model.json
import dev.dirijor.android.model.objects
import dev.dirijor.android.model.str
import dev.dirijor.android.net.enc
import kotlinx.coroutines.launch
import java.io.IOException
import java.util.UUID

private data class Permission(val id: String, val name: String, val detail: String)

private val PERMISSIONS = listOf(
    Permission("full", "Full access", "Runs everything without asking"),
    Permission("auto", "Auto", "Asks only before risky actions"),
    Permission("ask", "Ask first", "Asks before edits and commands"),
    Permission("plan", "Plan", "Reads and plans, changes nothing"),
)

@Composable
fun NewScreen(app: AppModel, link: MacLink, projectId: String, say: (String) -> Unit, back: () -> Unit, open: (Screen) -> Unit) {
    val book = app.notebook
    val place = link.mac.base
    var models by remember { mutableStateOf<ModelList?>(null) }
    var recent by remember { mutableStateOf(link.list.projects.filter { it.root.isNotEmpty() }) }
    var agents by remember { mutableStateOf(listOf<String>()) }
    var problem by remember { mutableStateOf("") }
    var folder by rememberSaveable { mutableStateOf(link.project(projectId)?.root.orEmpty().ifEmpty { book["new.folder:$place"] }) }
    var model by rememberSaveable { mutableStateOf(book["new.model:$place"]) }
    var permission by rememberSaveable { mutableStateOf(book["new.permission"].ifEmpty { "auto" }) }
    val draft = remember { Draft(book, "draft:$place:new") }
    val text = draft.text
    // The same message keeps its id, so trying again never starts two.
    var start by rememberSaveable { mutableStateOf(UUID.randomUUID().toString()) }
    var starting by remember { mutableStateOf(false) }
    var browsing by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    LaunchedEffect(text.isBlank()) { if (text.isBlank()) start = UUID.randomUUID().toString() }

    // Asked again when the Mac comes back.
    LaunchedEffect(link.connection) {
        if (models != null && recent.isNotEmpty()) return@LaunchedEffect
        try {
            models = ModelList.parse(link.api.get("/api/models"))
            recent = link.api.get("/api/projects").optJSONArray("projects").objects().map(Project::parse)
            agents = link.api.get("/api/agents").optJSONArray("agents").objects().filter { it.str("path").isNotEmpty() }
                .map { it.optJSONObject("kind")?.let { k -> k.optJSONObject("agent")?.str("id") ?: k.keys().asSequence().firstOrNull() } ?: it.str("kind") }
                .map { if (it == "claudeCode") "claude-code" else it }.filter { it.isNotEmpty() && it != "shell" }.distinct()
            problem = ""
        } catch (e: IOException) {
            problem = MacLink.sentence(e)
        }
    }
    val offered = models?.models.orEmpty().filter { it.available }
    val chosen = offered.firstOrNull { it.id == model } ?: offered.firstOrNull { it.id == models?.default } ?: offered.firstOrNull()
    val project = recent.firstOrNull { it.root == folder } ?: Project("", folder.substringAfterLast('/'), folder).takeIf { folder.isNotEmpty() } ?: recent.firstOrNull()

    fun spawn(kind: String, surface: String) {
        val root = project?.root ?: return
        if (starting) return
        starting = true
        scope.launch {
            try {
                val chat = surface == "chat"
                val row = link.api.post("/api/spawn", json(
                    "kind" to kind, "cwd" to root, "surface" to surface, "id" to start,
                    "prompt" to (if (chat) text.trim() else null), "model" to (if (chat) chosen?.id else null), "permMode" to (if (chat) permission else null),
                ), 60_000)
                book["new.folder:$place"] = root
                if (chat) { draft.set("") }
                val session = Session.parse(row.optJSONObject("session") ?: row)
                link.put(session)
                open(Screen.open(session))
            } catch (e: IOException) {
                say(MacLink.sentence(e))
            } finally {
                starting = false
            }
        }
    }

    Column(Modifier.fillMaxSize().background(ink.surface1)) {
        TopBar({ BarTitle("New session") }, back)
        ConnectionLine(link, open)
        Column(
            Modifier.weight(1f).fillMaxWidth().windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom + WindowInsetsSides.Horizontal))
                .verticalScroll(rememberScrollState()).padding(horizontal = 12.dp, vertical = 20.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Column(Modifier.widthIn(max = COLUMN), Arrangement.spacedBy(12.dp)) {
                Text("What can I help with?", Modifier.padding(start = 4.dp, bottom = 4.dp), style = Type.page)
                Chooser(project?.name?.ifEmpty { project.root } ?: "Choose a folder", "Project", { Glyph(Icons.folder, ink.secondary, 18.dp) }) { done ->
                    recent.take(12).forEach { p -> MenuRow(p.name, p.branch, checked = p.root == project?.root) { folder = p.root; done() } }
                    if (recent.isNotEmpty()) HorizontalDivider(color = ink.border)
                    MenuRow("Open folder…") { done(); browsing = true }
                }
                Composer(draft, "Ask anything…", tall = true) {
                    Row(Modifier.weight(1f)) {
                        Chip(chosen?.label ?: "Model", "Model", enabled = offered.isNotEmpty(), icon = chosen?.let { c -> { AgentMark(c.mark, 16.dp) } }, modifier = Modifier.weight(1f, false)) { done ->
                            offered.groupBy { it.kind }.entries.forEachIndexed { i, (kind, all) ->
                                if (i > 0) HorizontalDivider(color = ink.border)
                                Text(agentName(kind), Modifier.padding(start = 12.dp, top = 10.dp, bottom = 2.dp), style = Type.caption, color = ink.muted)
                                all.forEach { m -> MenuRow(m.label, icon = { AgentMark(m.mark) }, checked = m.id == chosen?.id) { model = m.id; book["new.model:$place"] = m.id; done() } }
                            }
                        }
                        Chip(PERMISSIONS.first { it.id == permission }.name, "Permission") { done ->
                            PERMISSIONS.forEach { p -> MenuRow(p.name, p.detail, checked = p.id == permission) { permission = p.id; book["new.permission"] = p.id; done() } }
                        }
                    }
                    if (starting) Box(Modifier.padding(16.dp)) { Working(size = 16.dp) }
                    else RoundAction(Icons.arrowUp, "Start", text.isNotBlank() && project != null && chosen != null && link.connection == Connection.Connected) { spawn(chosen!!.kind, "chat") }
                }
                if (problem.isNotEmpty() && link.connection == Connection.Connected) Text(problem, Modifier.padding(horizontal = 4.dp), style = Type.small, color = ink.failed)
                else if (models != null && offered.isEmpty()) Text("No agent is set up on your Mac. Add one in Diri’s settings there.", Modifier.padding(horizontal = 4.dp), style = Type.small, color = ink.secondary)
                Chooser("Open a terminal instead", "Terminal", { Glyph(Icons.terminal, ink.secondary, 18.dp) }, enabled = project != null && !starting && link.connection == Connection.Connected) { done ->
                    MenuRow("Terminal", icon = { AgentMark("shell") }) { done(); start = UUID.randomUUID().toString(); spawn("shell", "terminal") }
                    agents.forEach { a -> MenuRow(agentName(a), icon = { AgentMark(a) }) { done(); start = UUID.randomUUID().toString(); spawn(a, "terminal") } }
                }
            }
        }
    }
    if (browsing) FolderSheet(link, folder, { browsing = false }) { folder = it; browsing = false }
}

/** A line that opens a menu. */
@Composable
private fun Chooser(text: String, label: String, icon: @Composable () -> Unit, enabled: Boolean = true, menu: @Composable (done: () -> Unit) -> Unit) {
    var open by remember { mutableStateOf(false) }
    val shape = RoundedCornerShape(14.dp)
    Box {
        Row(
            Modifier.fillMaxWidth().clip(shape).border(1.dp, ink.border, shape).clickable(enabled, onClickLabel = "Choose", role = Role.DropdownList) { open = true }
                .semantics(mergeDescendants = true) { contentDescription = "$label, $text" }.heightIn(min = 50.dp).padding(horizontal = 14.dp),
            Arrangement.spacedBy(10.dp), Alignment.CenterVertically,
        ) {
            icon()
            Text(text, Modifier.weight(1f), style = Type.row, maxLines = 1, overflow = TextOverflow.Ellipsis, color = if (enabled) ink.text else ink.muted)
            Glyph(Icons.chevronDown, ink.muted, 16.dp)
        }
        DropdownMenu(open, { open = false }, containerColor = ink.surface3) { menu { open = false } }
    }
}

@Composable
private fun Chip(text: String, label: String, modifier: Modifier = Modifier, enabled: Boolean = true, icon: (@Composable () -> Unit)? = null, menu: @Composable (done: () -> Unit) -> Unit) {
    var open by remember { mutableStateOf(false) }
    Box(modifier) {
        Row(
            Modifier.clip(RoundedCornerShape(12.dp)).clickable(enabled, onClickLabel = "Choose", role = Role.DropdownList) { open = true }
                .semantics(mergeDescendants = true) { contentDescription = "$label, $text" }.heightIn(min = 48.dp).padding(horizontal = 8.dp),
            Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
        ) {
            icon?.invoke()
            Text(text, Modifier.weight(1f, false), style = Type.small, color = ink.secondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Glyph(Icons.chevronDown, ink.muted, 13.dp)
        }
        DropdownMenu(open, { open = false }, containerColor = ink.surface3) { menu { open = false } }
    }
}

private data class Listing(val path: String, val parent: String, val entries: List<Pair<String, String>>, val cut: Boolean)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun FolderSheet(link: MacLink, from: String, dismiss: () -> Unit, choose: (String) -> Unit) {
    var path by remember { mutableStateOf(from) }
    var listing by remember { mutableStateOf<Listing?>(null) }
    var problem by remember { mutableStateOf("") }
    LaunchedEffect(path) {
        try {
            val o = link.api.get("/api/directories" + if (path.isEmpty()) "" else "?path=${enc(path)}")
            listing = Listing(o.str("path"), o.str("parent"), o.optJSONArray("entries").objects().map { it.str("name") to it.str("path") }, o.optBoolean("truncated"))
            problem = ""
        } catch (e: IOException) {
            problem = MacLink.sentence(e)
        }
    }
    ModalBottomSheet(dismiss, containerColor = ink.surface1) {
        val here = listing
        Row(Modifier.fillMaxWidth().padding(start = 4.dp, end = 12.dp, bottom = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            if (!here?.parent.isNullOrEmpty()) IconTap(Icons.back, "Up one folder", ink.text) { path = here!!.parent } else Spacer(Modifier.padding(start = 12.dp))
            Text(here?.path?.substringAfterLast('/')?.ifEmpty { "/" } ?: "", Modifier.weight(1f), style = Type.bar, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Press("Use this folder", Weight.Filled, enabled = here != null) { choose(here!!.path) }
        }
        HorizontalDivider(color = ink.border)
        if (problem.isNotEmpty()) Empty(problem, Modifier.align(Alignment.CenterHorizontally))
        else if (here != null && here.entries.isEmpty()) Empty("No folders in here", Modifier.align(Alignment.CenterHorizontally))
        LazyColumn(Modifier.heightIn(min = 320.dp)) {
            items(here?.entries.orEmpty(), { it.second }) { (name, at) ->
                Row(Modifier.fillMaxWidth().clickable(role = Role.Button) { path = at }.heightIn(min = 52.dp).padding(horizontal = 16.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
                    Glyph(Icons.folder, ink.muted, 18.dp)
                    Text(name, Modifier.weight(1f), style = Type.row, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Glyph(Icons.chevronRight, ink.muted, 14.dp)
                }
            }
            if (here?.cut == true) item { Text("Only the first folders are shown.", Modifier.padding(16.dp), style = Type.caption, color = ink.muted) }
        }
    }
}
