package dev.dirijor.android.ui

import android.content.ClipData
import android.graphics.Paint
import android.graphics.Typeface
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.drawIntoCanvas
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.input.key.Key as ComposeKey
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import dev.dirijor.android.data.MacLink
import dev.dirijor.android.data.TerminalModel
import dev.dirijor.android.model.Grid
import dev.dirijor.android.model.Line
import dev.dirijor.android.model.Run
import dev.dirijor.android.model.cellWidth
import kotlinx.coroutines.launch
import kotlin.math.ceil

/** One size of terminal text, measured once. */
private class Cell(val size: Float) {
    val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.SUBPIXEL_TEXT_FLAG).apply { typeface = Typeface.MONOSPACE; textSize = size }
    val width = paint.measureText("M")
    val height = ceil(paint.fontMetrics.let { it.descent - it.ascent })
    val base = -paint.fontMetrics.ascent

    companion object {
        /** The size at which [cols] columns fill [width]. */
        fun fitting(width: Float, cols: Int) = width / cols / (Cell(100f).width / 100f)
    }
}

/** Terminals stay dark, as on the Mac. */
@Composable
fun TerminalScreen(link: MacLink, id: String, say: (String) -> Unit, back: () -> Unit, go: (Screen) -> Unit) = DiriTheme(isDark = true) {
    val term = remember(link, id) { TerminalModel(link, id) }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val scope = rememberCoroutineScope()
    val clipboard = LocalClipboard.current
    var large by rememberSaveable { mutableStateOf(false) }
    var phoneSized by remember { mutableStateOf(false) }
    var fitCols by remember { mutableIntStateOf(0) }
    var fitRows by remember { mutableIntStateOf(0) }
    LaunchedEffect(term) { lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) { term.run() } }
    LaunchedEffect(term) { link.post(id, "seen") }
    LaunchedEffect(term.notice) { if (term.notice.isNotEmpty()) { say(term.notice); term.notice = "" } }
    // The Mac gets its own size back when this phone stops looking.
    DisposableEffect(term) { onDispose { if (phoneSized) link.scope.launch { term.refit() } } }

    Column(Modifier.fillMaxSize().background(ink.surface0)) {
        SessionBar(link, term.session, say, back, go) { done ->
            MenuRow(if (large) "Fit to width" else "Larger text") { large = !large; done() }
            MenuRow(if (phoneSized) "Resize back to Mac" else "Resize to this phone", enabled = term.live) {
                done()
                val on = !phoneSized
                phoneSized = on
                scope.launch { if (on) term.resize(fitCols, fitRows) else term.refit() }
            }
            MenuRow("Copy text on screen", enabled = term.grid != null) {
                done()
                scope.launch { term.text().let { if (it.isNotEmpty()) clipboard.setClipEntry(ClipEntry(ClipData.newPlainText("Terminal", it))) } }
            }
        }
        ConnectionLine(link, go)
        BoxWithConstraints(Modifier.weight(1f).fillMaxWidth().windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal)).padding(horizontal = 4.dp)) {
            val density = LocalDensity.current
            val wide = constraints.maxWidth.toFloat()
            val tall = constraints.maxHeight.toFloat()
            val normal = with(density) { 12.sp.toPx() }
            LaunchedEffect(wide, tall, normal) { Cell(normal).let { fitCols = (wide / it.width).toInt(); fitRows = (tall / it.height).toInt() } }
            val grid = term.grid
            if (grid != null && grid.cols > 0) {
                val floor = with(density) { 8.dp.toPx() }
                val size = if (large) with(density) { 13.sp.toPx() } else Cell.fitting(wide, grid.cols).coerceIn(floor, normal * 1.2f)
                Screenful(term, grid, remember(size) { Cell(size) }, wide)
            }
            when {
                term.refusal.isNotEmpty() -> Empty(term.refusal, Modifier.align(Alignment.Center).background(ink.surface0))
                grid == null -> Working(size = 20.dp, modifier = Modifier.align(Alignment.Center))
                !term.live && !term.ended -> Text(
                    "Reconnecting…",
                    Modifier.align(Alignment.TopCenter).padding(8.dp).clip(RoundedCornerShape(16.dp)).background(ink.surface3).padding(horizontal = 14.dp, vertical = 7.dp),
                    style = Type.caption, color = ink.secondary,
                )
            }
        }
        TerminalFoot(term)
    }
}

@Composable
private fun Screenful(term: TerminalModel, grid: Grid, cell: Cell, wide: Float) {
    val density = LocalDensity.current
    val list = rememberLazyListState()
    var following by remember { mutableStateOf(true) }
    LaunchedEffect(list) {
        snapshotFlow { list.isScrollInProgress to (list.firstVisibleItemIndex == 0 && list.firstVisibleItemScrollOffset < cell.height) }
            .collect { (moving, atEnd) -> if (moving || atEnd) following = atEnd }
    }
    val rows = remember(grid) { grid.used }
    val total = grid.historySize + rows
    val seen = remember { mutableIntStateOf(total) }
    SideEffect { if (seen.intValue != total) { if (following) list.requestScrollToItem(0); seen.intValue = total } }
    val width = maxOf(wide, cell.width * grid.cols)
    val height = with(density) { cell.height.toDp() }
    val drags = if (!grid.altScreen && !grid.mouse) Modifier else {
        val left = remember { mutableFloatStateOf(0f) }
        // A full-screen program scrolls itself, so a drag goes to it as a wheel.
        Modifier.pointerInput(cell) {
            detectVerticalDragGestures { change, by ->
                left.floatValue += by
                val lines = (left.floatValue / cell.height).toInt()
                if (lines != 0) {
                    left.floatValue -= lines * cell.height
                    term.scroll(lines, (change.position.x / cell.width).toInt().coerceIn(0, grid.cols - 1), (change.position.y / cell.height).toInt().coerceIn(0, rows - 1))
                }
            }
        }
    }
    Box(Modifier.fillMaxSize().horizontalScroll(rememberScrollState()).then(drags)) {
        LazyColumn(Modifier.width(with(density) { width.toDp() }).fillMaxHeight(), list, reverseLayout = true, userScrollEnabled = drags === Modifier, verticalArrangement = Arrangement.Bottom) {
            items(total, { total - 1 - it }) { fromEnd ->
                val at = total - 1 - fromEnd
                val row = at - grid.historySize
                val line = if (row >= 0) grid.lines[row] else term.history[at]
                if (row < 0 && line == null) LaunchedEffect(at) { term.need(at) }
                val cursor = if (row >= 0 && grid.cursor.visible && grid.cursor.y == row) grid.cursor.x else -1
                Spacer(
                    Modifier.fillMaxWidth().height(height)
                        .semantics { contentDescription = line?.joinToString("") { it.text }?.trim().orEmpty() }
                        .drawBehind { if (line != null) drawLine(line, cell, grid.palette.fg, grid.palette.bg, cursor) },
                )
            }
        }
    }
}

private fun DrawScope.drawLine(line: Line, cell: Cell, fg: Int, bg: Int, cursor: Int) = drawIntoCanvas { canvas ->
    val c = canvas.nativeCanvas
    val p = cell.paint
    var col = 0
    for (run in line) {
        val inverse = run.attrs and Run.INVERSE != 0
        var front = if (run.fg != 0) run.fg else fg
        var behind = if (run.bg != 0) run.bg else 0
        if (inverse) { val f = front; front = if (behind != 0) behind else bg; behind = f }
        if (run.attrs and Run.DIM != 0) front = (front and 0xFFFFFF) or (0x99 shl 24)
        var wide = 0
        run.text.codePoints().forEach { wide += cellWidth(it) }
        if (behind != 0) { p.color = behind; c.drawRect(col * cell.width, 0f, (col + wide) * cell.width, cell.height, p) }
        if (run.attrs and Run.HIDDEN == 0) {
            p.color = front
            p.isFakeBoldText = run.attrs and Run.BOLD != 0
            p.textSkewX = if (run.attrs and Run.ITALIC != 0) -.2f else 0f
            p.isUnderlineText = run.attrs and Run.UNDERLINE != 0
            p.isStrikeThruText = run.attrs and Run.STRIKE != 0
            if (run.text.all { it.code in 32..126 }) {
                if (run.text.isNotBlank() || run.attrs and (Run.UNDERLINE or Run.STRIKE) != 0) c.drawText(run.text, col * cell.width, cell.base, p)
            } else {
                // Other scripts come from other fonts, so every character is put in its own cell.
                var x = col
                var i = 0
                while (i < run.text.length) {
                    val from = i
                    val w = cellWidth(run.text.codePointAt(i))
                    i += Character.charCount(run.text.codePointAt(i))
                    while (i < run.text.length && cellWidth(run.text.codePointAt(i)) == 0) i += Character.charCount(run.text.codePointAt(i))
                    c.drawText(run.text, from, i, x * cell.width, cell.base, p)
                    x += w
                }
            }
            p.isFakeBoldText = false; p.textSkewX = 0f; p.isUnderlineText = false; p.isStrikeThruText = false
        }
        col += wide
    }
    if (cursor >= 0) { p.color = (fg and 0xFFFFFF) or (0x80 shl 24); c.drawRect(cursor * cell.width, 0f, (cursor + 1) * cell.width, cell.height, p) }
}

private data class Key(val face: String, val said: String, val name: String = "", val text: String = "")

private val KEYS = listOf(
    Key("esc", "Escape", "escape"), Key("tab", "Tab", "tab"), Key("ctrl", "Control"), Key("↑", "Up", "up"), Key("↓", "Down", "down"), Key("←", "Left", "left"), Key("→", "Right", "right"),
    Key("enter", "Return", "enter"), Key("del", "Delete", "backspace"), Key("^C", "Control C", "ctrl-c"), Key("⇧tab", "Shift Tab", "shift-tab"), Key("/", "Slash", text = "/"), Key("|", "Pipe", text = "|"),
)

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun TerminalFoot(term: TerminalModel) {
    var control by remember { mutableStateOf(false) }
    val session = term.session
    LaunchedEffect(term) { term.draft.keep() }
    Column(
        Modifier.fillMaxWidth().background(ink.surface1).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom + WindowInsetsSides.Horizontal)),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        if (term.ended) { Text("This session has ended.", Modifier.padding(16.dp), style = Type.small, color = ink.secondary); return@Column }
        session?.needsInput?.takeIf { session.asking }?.let { need ->
            Column(Modifier.fillMaxWidth().background(ink.surface2).padding(12.dp), Arrangement.spacedBy(8.dp)) {
                Text(need.summary.ifEmpty { "Needs you" }, style = Type.small, color = ink.waiting, maxLines = 3)
                if (need.options.isNotEmpty()) FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    need.options.take(9).forEachIndexed { i, o -> Press("${i + 1}. $o", Weight.Plain, enabled = term.live) { term.type("${i + 1}") } }
                }
            }
        }
        Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 4.dp)) {
            KEYS.forEach { k ->
                val on = k.said == "Control" && control
                Box(
                    Modifier.padding(horizontal = 2.dp, vertical = 4.dp).clip(RoundedCornerShape(10.dp)).background(if (on) ink.text else ink.hover)
                        .clickable(term.live, k.said, Role.Button) { if (k.name.isNotEmpty()) term.key(k.name) else if (k.text.isNotEmpty()) term.type(k.text) else control = !control }
                        .heightIn(min = 44.dp).widthIn(min = 44.dp).padding(horizontal = 10.dp).semantics { contentDescription = k.said },
                    Alignment.Center,
                ) { Text(k.face, style = Type.small, color = if (on) ink.surface1 else ink.text) }
            }
        }
        val shape = RoundedCornerShape(22.dp)
        Row(
            Modifier.padding(start = 12.dp, end = 12.dp, bottom = 8.dp).widthIn(max = COLUMN).fillMaxWidth().clip(shape).background(ink.surface2).border(1.dp, ink.borderStrong, shape),
            verticalAlignment = Alignment.Bottom,
        ) {
            val hint = if (control) "Type a letter for Control" else "Type here…"
            Box(Modifier.weight(1f).heightIn(min = 48.dp).padding(start = 16.dp, top = 12.dp, bottom = 12.dp), Alignment.CenterStart) {
                if (term.draft.field.text.isEmpty()) Text(hint, style = Type.body, color = ink.muted)
                BasicTextField(
                    term.draft.field,
                    Modifier.fillMaxWidth().semantics { contentDescription = hint }.onPreviewKeyEvent {
                        // A keyboard's own Return sends; with Shift it starts a new line.
                        if (it.key != ComposeKey.Enter || it.isShiftPressed) return@onPreviewKeyEvent false
                        if (it.type == KeyEventType.KeyDown && term.live) term.send()
                        true
                    },
                    inputTransformation = {
                        // With Control held, the next letter goes to the terminal instead of the field.
                        if (control && changes.changeCount == 1) {
                            val letter = asCharSequence().substring(changes.getRange(0).min, changes.getRange(0).max).lastOrNull()?.lowercaseChar()
                            if (letter != null && letter in 'a'..'z') {
                                revertAllChanges()
                                control = false
                                term.type((letter - 'a' + 1).toChar().toString())
                            }
                        }
                    },
                    textStyle = Type.body.copy(color = ink.text), cursorBrush = SolidColor(ink.text), lineLimits = TextFieldLineLimits.MultiLine(maxHeightInLines = 5),
                    keyboardOptions = KeyboardOptions(KeyboardCapitalization.None, autoCorrectEnabled = session?.kind != "shell", imeAction = ImeAction.Send),
                    onKeyboardAction = { if (term.live) term.send() },
                )
            }
            RoundAction(Icons.arrowUp, if (term.draft.field.text.isEmpty()) "Return" else "Send", term.live) { term.send() }
        }
    }
}
