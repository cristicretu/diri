package dev.dirijor.android.ui

import android.content.ClipData
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import dev.dirijor.android.text.Block
import dev.dirijor.android.text.Highlight
import dev.dirijor.android.text.Rich
import dev.dirijor.android.text.Style
import dev.dirijor.android.text.Token
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

@Composable
fun rich(r: Rich): AnnotatedString {
    if (r.spans.isEmpty()) return AnnotatedString(r.text)
    val i = ink
    return remember(r, i) {
        buildAnnotatedString {
            append(r.text)
            for (s in r.spans) when (s.style) {
                Style.Bold -> addStyle(SpanStyle(fontWeight = FontWeight.SemiBold), s.from, s.to)
                Style.Italic -> addStyle(SpanStyle(fontStyle = FontStyle.Italic), s.from, s.to)
                Style.Strike -> addStyle(SpanStyle(textDecoration = TextDecoration.LineThrough), s.from, s.to)
                Style.Code -> addStyle(SpanStyle(fontFamily = FontFamily.Monospace, fontSize = .88.em, background = i.hover), s.from, s.to)
                Style.Link -> addLink(LinkAnnotation.Url(s.url, TextLinkStyles(SpanStyle(color = i.link))), s.from, s.to)
            }
        }
    }
}

@Composable
fun Prose(block: Block, modifier: Modifier = Modifier) {
    when (block) {
        is Block.Paragraph -> Words(block.body, Type.body, modifier)
        is Block.Heading -> Words(
            block.body,
            when (block.level) { 1 -> Type.body.copy(fontSize = 21.sp, lineHeight = 27.sp); 2 -> Type.body.copy(fontSize = 18.sp, lineHeight = 25.sp); else -> Type.body }
                .copy(fontWeight = FontWeight.SemiBold),
            modifier.padding(top = 6.dp).semantics { heading() },
        )
        is Block.Item -> Row(modifier.padding(start = 18.dp * minOf(block.depth, 4)), Arrangement.spacedBy(8.dp)) {
            Text(block.marker, Modifier.widthIn(min = 14.dp), style = Type.body, color = ink.secondary)
            Words(block.body, Type.body)
        }
        is Block.Quote -> Row(modifier.height(IntrinsicSize.Min), Arrangement.spacedBy(12.dp)) {
            Box(Modifier.width(3.dp).fillMaxHeight().background(ink.borderStrong, RoundedCornerShape(2.dp)))
            Words(block.body, Type.body.copy(color = ink.secondary))
        }
        is Block.Code -> CodeBlock(block, modifier)
        is Block.Table -> Table(block, modifier)
        Block.Rule -> HorizontalDivider(modifier.padding(vertical = 8.dp), color = ink.border)
    }
}

@Composable
private fun Words(body: Rich, style: TextStyle, modifier: Modifier = Modifier) =
    SelectionContainer(modifier) { Text(rich(body), style = style) }

@Composable
private fun CodeBlock(block: Block.Code, modifier: Modifier) {
    val shape = RoundedCornerShape(12.dp)
    Column(modifier.fillMaxWidth().clip(shape).background(ink.surface2).border(1.dp, ink.border, shape)) {
        Row(Modifier.fillMaxWidth().padding(start = 14.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(block.language, Modifier.weight(1f), style = Type.caption, color = ink.muted, maxLines = 1)
            CopyButton(block.source)
        }
        HorizontalDivider(color = ink.border)
        SelectionContainer {
            Text(coloured(block.source, block.language), Modifier.horizontalScroll(rememberScrollState()).padding(14.dp), style = Type.code, softWrap = false)
        }
    }
}

@Composable
fun coloured(source: String, language: String): AnnotatedString {
    val i = ink
    return remember(source, language, i) {
        buildAnnotatedString {
            append(source)
            for (m in Highlight.marks(source, language)) addStyle(
                SpanStyle(color = when (m.token) {
                    Token.Keyword -> i.keyword; Token.String -> i.string; Token.Number -> i.number; Token.Comment -> i.muted; Token.Type -> i.type
                }), m.from, m.to,
            )
        }
    }
}

@Composable
private fun CopyButton(text: String) {
    val clipboard = LocalClipboard.current
    val scope = rememberCoroutineScope()
    var copied by remember { mutableStateOf(false) }
    if (copied) LaunchedEffect(Unit) { delay(1_500); copied = false }
    Box(
        Modifier.clip(RoundedCornerShape(10.dp)).clickable(onClickLabel = "Copy code", role = Role.Button) {
            scope.launch { clipboard.setClipEntry(ClipEntry(ClipData.newPlainText("Code", text))); copied = true }
        }.heightIn(min = 44.dp).padding(horizontal = 14.dp),
        Alignment.Center,
    ) { Text(if (copied) "Copied" else "Copy", style = Type.caption, color = ink.secondary) }
}

@Composable
private fun Table(table: Block.Table, modifier: Modifier) {
    val shape = RoundedCornerShape(12.dp)
    val columns = table.rows.first().size
    // Columns as wide as their longest cell, so rows line up without measuring twice.
    val widths = remember(table) { List(columns) { c -> (table.rows.maxOf { it[c].text.length } * 8 + 26).coerceIn(56, 220) } }
    SelectionContainer(modifier.clip(shape).border(1.dp, ink.border, shape)) {
        Column(Modifier.horizontalScroll(rememberScrollState())) {
            table.rows.forEachIndexed { i, row ->
                if (i > 0) HorizontalDivider(Modifier.width(widths.sum().dp), color = ink.border)
                Row(if (i == 0) Modifier.background(ink.hover) else Modifier) {
                    row.forEachIndexed { c, cell ->
                        Text(rich(cell), Modifier.width(widths[c].dp).padding(horizontal = 12.dp, vertical = 9.dp), style = Type.small,
                            fontWeight = if (i == 0) FontWeight.SemiBold else null)
                    }
                }
            }
        }
    }
}
