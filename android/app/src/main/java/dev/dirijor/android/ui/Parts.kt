package dev.dirijor.android.ui

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MenuDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.delay

/** Wide screens keep a readable column. */
val COLUMN = 720.dp

/** A round 48 dp target around a small icon. */
@Composable
fun IconTap(icon: ImageVector, label: String, color: Color = ink.secondary, size: Dp = 20.dp, enabled: Boolean = true, onClick: () -> Unit) {
    Box(
        Modifier.size(48.dp).clip(CircleShape).alpha(if (enabled) 1f else .35f).clickable(enabled, label, Role.Button, onClick = onClick),
        Alignment.Center,
    ) { Glyph(icon, color, size, label) }
}

@Composable
fun TopBar(title: @Composable RowScope.() -> Unit, onBack: (() -> Unit)? = null, actions: @Composable RowScope.() -> Unit = {}) {
    Column(Modifier.background(ink.surface1)) {
        Row(Modifier.windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal)).fillMaxWidth().heightIn(min = 56.dp).padding(horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            if (onBack != null) IconTap(Icons.back, "Back", ink.text, 22.dp, onClick = onBack)
            Row(Modifier.weight(1f).padding(start = if (onBack == null) 16.dp else 4.dp), verticalAlignment = Alignment.CenterVertically, content = title)
            actions()
        }
        HorizontalDivider(color = ink.border)
    }
}

@Composable
fun RowScope.BarTitle(text: String, modifier: Modifier = Modifier) =
    Text(text, modifier.weight(1f, false).semantics { heading() }, style = Type.bar, maxLines = 1, overflow = TextOverflow.Ellipsis)

enum class Weight { Filled, Plain, Quiet }

@Composable
fun Press(text: String, weight: Weight, modifier: Modifier = Modifier, enabled: Boolean = true, color: Color = Color.Unspecified, onClick: () -> Unit) {
    val shape = RoundedCornerShape(12.dp)
    val base = modifier.heightIn(min = 48.dp).clip(shape).alpha(if (enabled) 1f else .4f)
    val dressed = when (weight) {
        Weight.Filled -> base.background(ink.primary)
        Weight.Plain -> base.border(1.dp, ink.borderStrong, shape)
        Weight.Quiet -> base
    }
    Box(dressed.clickable(enabled, role = Role.Button, onClick = onClick).padding(horizontal = 16.dp, vertical = 12.dp), Alignment.Center) {
        val tint = if (color != Color.Unspecified) color else if (weight == Weight.Filled) ink.onPrimary else ink.text
        Text(text, style = Type.label, color = tint, textAlign = TextAlign.Center)
    }
}

@Composable
fun MenuRow(text: String, detail: String = "", icon: (@Composable () -> Unit)? = null, checked: Boolean = false, danger: Boolean = false, enabled: Boolean = true, onClick: () -> Unit) {
    DropdownMenuItem(
        text = {
            Column(Modifier.padding(vertical = if (detail.isEmpty()) 0.dp else 8.dp)) {
                Text(text, style = Type.row, maxLines = 2, overflow = TextOverflow.Ellipsis)
                if (detail.isNotEmpty()) Text(detail, style = Type.caption, color = ink.muted)
            }
        },
        onClick = onClick,
        enabled = enabled,
        leadingIcon = icon,
        trailingIcon = if (checked) ({ Glyph(Icons.check, ink.text, 18.dp, "Selected") }) else null,
        colors = MenuDefaults.itemColors(textColor = if (danger) ink.failed else ink.text),
    )
}

/** Diri's working mark: nine dots, a light running round them. It steps rather than glides, so an open chat barely costs. */
@Composable
fun Working(color: Color = ink.secondary, size: Dp = 14.dp, modifier: Modifier = Modifier) {
    val still = android.provider.Settings.Global.getFloat(LocalContext.current.contentResolver, android.provider.Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f
    val at = remember { mutableIntStateOf(0) }
    if (!still) LaunchedEffect(Unit) { while (true) { delay(130); at.intValue = (at.intValue + 1) % 8 } }
    Canvas(modifier.size(size)) {
        val dot = this.size.width * .22f
        val gap = (this.size.width - dot * 3) / 2
        for (i in 0 until 9) {
            val ring = RING.indexOf(i)
            val behind = if (ring < 0) 8 else (at.intValue - ring + 8) % 8
            val alpha = if (still) .7f else (1f - behind * .16f).coerceAtLeast(.18f)
            drawOval(color.copy(alpha = color.alpha * alpha), Offset(i % 3 * (dot + gap), i / 3 * (dot + gap)), Size(dot, dot))
        }
    }
}

private val RING = listOf(0, 1, 2, 5, 8, 7, 6, 3)

@Composable
fun Dot(color: Color, size: Dp = 8.dp) = Box(Modifier.size(size).background(color, CircleShape))

@Composable
fun Empty(text: String, modifier: Modifier = Modifier, action: @Composable () -> Unit = {}) {
    Column(modifier.padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(16.dp)) {
        Text(text, style = Type.body, color = ink.secondary, textAlign = TextAlign.Center)
        action()
    }
}
