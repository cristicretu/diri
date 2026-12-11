package dev.dirijor.android.ui

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.dirijor.android.data.MacLink
import dev.dirijor.android.model.ChangedFile
import dev.dirijor.android.net.Refused
import dev.dirijor.android.net.enc
import dev.dirijor.android.text.Diff
import dev.dirijor.android.text.DiffLine
import dev.dirijor.android.text.LineKind
import java.io.IOException
import kotlinx.coroutines.flow.filterNotNull

private sealed interface Patch {
    data class Lines(val lines: List<DiffLine>, val cut: Boolean) : Patch
    data class Failed(val words: String) : Patch
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
fun ChangesScreen(link: MacLink, id: String, back: () -> Unit) {
    val root = "/api/session/${enc(id)}/changes"
    var files by remember { mutableStateOf<List<ChangedFile>?>(null) }
    var problem by remember { mutableStateOf("") }
    var tries by remember { mutableIntStateOf(0) }
    val open = remember { mutableStateMapOf<String, Boolean>() }
    val patches = remember { mutableStateMapOf<String, Patch>() }
    LaunchedEffect(tries) {
        problem = ""
        try {
            val all = ChangedFile.parseAll(link.api.get("$root?scope=all", 30_000).optJSONArray("files"))
            // A small change shows at once; a large one waits to be opened file by file.
            if (all.sumOf { it.added + it.removed } <= 400 && all.size <= 20) all.forEach { open[it.path] = true }
            files = all
        } catch (e: Refused) {
            problem = if (e.code == 404) "This folder isn’t a Git repository, so there are no changes to show." else "Can’t load the changes. ${MacLink.sentence(e)}"
        } catch (e: IOException) {
            problem = "Can’t load the changes. ${MacLink.sentence(e)}"
        }
    }
    val list = files
    // One at a time, in the order they are shown.
    LaunchedEffect(Unit) {
        snapshotFlow { files.orEmpty().firstOrNull { open[it.path] == true && it.path !in patches && !it.binary } }.filterNotNull().collect { f ->
            patches[f.path] = try {
                val o = link.api.get("$root/file?scope=all&path=${enc(f.path)}" + if (f.oldPath.isEmpty()) "" else "&oldPath=${enc(f.oldPath)}", 30_000)
                Patch.Lines(Diff.parse(o.optString("patch")), o.optBoolean("truncated"))
            } catch (e: IOException) {
                Patch.Failed(MacLink.sentence(e))
            }
        }
    }

    Column(Modifier.fillMaxSize().background(ink.surface1)) {
        TopBar({
            Column(Modifier.padding(vertical = 6.dp)) {
                Row { BarTitle("Changes") }
                if (!list.isNullOrEmpty()) Text(if (list.size == 1) "1 file" else "${list.size} files", style = Type.caption, color = ink.muted)
            }
        }, back)
        when {
            problem.isNotEmpty() -> Empty(problem, Modifier.align(Alignment.CenterHorizontally).padding(top = 48.dp)) { Press("Try again", Weight.Plain) { tries++ } }
            list == null -> Box(Modifier.fillMaxSize(), Alignment.Center) { Working(size = 20.dp) }
            list.isEmpty() -> Empty("No changes", Modifier.align(Alignment.CenterHorizontally).padding(top = 48.dp))
            else -> LazyColumn(
                Modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal)),
                contentPadding = WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom).asPaddingValues(),
            ) {
                list.forEach { f ->
                    val isOpen = open[f.path] == true
                    stickyHeader(f.path, "file") { FileRow(f, isOpen) { open[f.path] = !isOpen } }
                    if (isOpen && f.binary) item("${f.path}/note", "note") { Note("Not a text file") }
                    else if (isOpen) when (val p = patches[f.path]) {
                        is Patch.Lines -> {
                            if (p.lines.isEmpty()) item("${f.path}/note", "note") { Note(if (f.oldPath.isEmpty()) "No text changes" else "Moved from ${f.oldPath}") }
                            itemsIndexed(p.lines, { i, _ -> "${f.path}/$i" }, { _, _ -> "line" }) { _, l -> LineRow(l) }
                            if (p.cut) item("${f.path}/cut", "note") { Note("This file is too long to show in full.") }
                        }
                        is Patch.Failed -> item("${f.path}/note", "note") { Note(p.words) }
                        null -> item("${f.path}/note", "note") { Box(Modifier.padding(16.dp)) { Working() } }
                    }
                }
            }
        }
    }
}

@Composable
private fun FileRow(f: ChangedFile, open: Boolean, toggle: () -> Unit) {
    Column(Modifier.background(ink.surface1)) {
        Row(
            Modifier.fillMaxWidth().clickable(role = Role.Button, onClick = toggle)
                .semantics(mergeDescendants = true) { stateDescription = if (open) "Open" else "Closed"; contentDescription = "${f.path}, ${f.added} added, ${f.removed} removed" }
                .heightIn(min = 48.dp).padding(horizontal = 16.dp, vertical = 8.dp),
            Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
        ) {
            Glyph(Icons.chevronRight, ink.muted, 14.dp, modifier = Modifier.rotate(if (open) 90f else 0f))
            Column(Modifier.weight(1f)) {
                Text(f.path.substringAfterLast('/'), style = Type.small, maxLines = 1, overflow = TextOverflow.Ellipsis)
                f.path.substringBeforeLast('/', "").let { if (it.isNotEmpty()) Text(it, style = Type.caption, color = ink.muted, maxLines = 1, overflow = TextOverflow.StartEllipsis) }
            }
            if (f.added > 0) Text("+${f.added}", style = Type.caption, color = ink.string)
            if (f.removed > 0) Text("−${f.removed}", style = Type.caption, color = ink.failed)
        }
        HorizontalDivider(color = ink.border)
    }
}

@Composable
private fun Note(text: String) = Text(text, Modifier.fillMaxWidth().padding(16.dp), style = Type.small, color = ink.muted)

@Composable
private fun LineRow(l: DiffLine) {
    if (l.kind == LineKind.Gap) {
        Text("⋯", Modifier.fillMaxWidth().background(ink.hover).padding(start = 18.dp), style = Type.code, color = ink.muted)
        return
    }
    val tint = when (l.kind) { LineKind.Added -> ink.running.copy(.13f); LineKind.Removed -> ink.failed.copy(.12f); else -> Color.Transparent }
    val gutter = with(LocalDensity.current) { 30.sp.toDp() }
    val said = when (l.kind) { LineKind.Added -> "Added: "; LineKind.Removed -> "Removed: "; else -> "" } + l.text
    Row(Modifier.fillMaxWidth().background(tint).padding(end = 8.dp).semantics(mergeDescendants = true) { contentDescription = said }) {
        Text("${if (l.kind == LineKind.Removed) l.old else l.new}", Modifier.width(gutter + 8.dp), style = Type.code.copy(fontSize = 11.sp), color = ink.muted, textAlign = TextAlign.End, maxLines = 1)
        Text(when (l.kind) { LineKind.Added -> "+"; LineKind.Removed -> "−"; else -> " " }, Modifier.padding(horizontal = 6.dp), style = Type.code, color = ink.secondary)
        Text(l.text.replace("\t", "    "), Modifier.weight(1f), style = Type.code)
    }
}
