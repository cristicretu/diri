package dev.dirijor.android.ui

import androidx.compose.foundation.Image
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.PathFillType
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.addPathNodes
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.foundation.layout.size

private fun builder() = ImageVector.Builder(defaultWidth = 24.dp, defaultHeight = 24.dp, viewportWidth = 24f, viewportHeight = 24f)

internal fun stroked(vararg paths: String): ImageVector = builder().apply {
    for (p in paths) addPath(addPathNodes(p), stroke = SolidColor(Color.Black), strokeLineWidth = 1.9f, strokeLineCap = StrokeCap.Round, strokeLineJoin = StrokeJoin.Round)
}.build()

internal fun filled(vararg paths: String): ImageVector = builder().apply {
    for (p in paths) addPath(addPathNodes(p), pathFillType = PathFillType.EvenOdd, fill = SolidColor(Color.Black))
}.build()

@Composable
fun Glyph(icon: ImageVector, color: Color, size: Dp = 20.dp, label: String? = null, modifier: Modifier = Modifier) =
    Image(icon, label, modifier.size(size), colorFilter = ColorFilter.tint(color))

/** The maker's mark for an agent; Diri's own terminal glyph for a shell. */
@Composable
fun AgentMark(kind: String, size: Dp = 18.dp, modifier: Modifier = Modifier) {
    val (icon, color) = when (kind) {
        "claude-code", "claude" -> Icons.claude to Color(0xFFD97857)
        "codex", "openai" -> Icons.openAI to ink.text
        "gemini" -> Icons.gemini to Color(0xFF4F8FFA)
        "opencode" -> Icons.openCode to ink.text
        "cursor", "cursor-agent" -> Icons.cursor to ink.text
        "shell", "" -> Icons.terminal to ink.secondary
        else -> Icons.chat to ink.secondary
    }
    Glyph(icon, color, size, modifier = modifier)
}

fun agentName(kind: String): String = when (kind) {
    "claude-code", "claude" -> "Claude Code"
    "codex" -> "Codex"
    "gemini" -> "Gemini"
    "cursor", "cursor-agent" -> "Cursor"
    "opencode" -> "OpenCode"
    "shell" -> "Terminal"
    "acp" -> "Other agents"
    else -> kind.replaceFirstChar { it.uppercase() }
}
