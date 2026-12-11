package dev.dirijor.android.ui

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.text.selection.LocalTextSelectionColors
import androidx.compose.foundation.text.selection.TextSelectionColors
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.LineHeightStyle
import androidx.compose.ui.unit.sp

/** Diri's colours, as on the Mac. */
@Immutable
data class Ink(
    val surface0: Color, val surface1: Color, val surface2: Color, val surface3: Color,
    val border: Color, val borderStrong: Color, val hover: Color, val active: Color, val tile: Color,
    val text: Color, val secondary: Color, val muted: Color,
    val primary: Color, val onPrimary: Color,
    val running: Color, val waiting: Color, val failed: Color,
    val keyword: Color, val string: Color, val number: Color, val type: Color, val link: Color,
)

private val light = Ink(
    Color(0xFFF2F2F4), Color(0xFFFFFFFF), Color(0xFFF7F7F9), Color(0xFFFFFFFF),
    Color.Black.copy(.085f), Color.Black.copy(.16f), Color.Black.copy(.055f), Color.Black.copy(.095f), Color.Black.copy(.08f),
    Color(0xFF111111), Color(0xFF48484D), Color(0xFF63636A),
    Color(0xFF171717), Color(0xFFFFFFFF),
    Color(0xFF22C55E), Color(0xFFB45309), Color(0xFFDC2626),
    Color(0xFF8738BD), Color(0xFF1C8040), Color(0xFFB85C14), Color(0xFF1A6BB8), Color(0xFF1F70DB),
)
private val dark = Ink(
    Color(0xFF0F0F10), Color(0xFF161617), Color(0xFF1E1E20), Color(0xFF252528),
    Color.White.copy(.09f), Color.White.copy(.17f), Color.White.copy(.06f), Color.White.copy(.11f), Color.White.copy(.10f),
    Color(0xFFF5F5F7), Color(0xFFBDBDC2), Color(0xFF8E8E93),
    Color(0xFFF5F5F7), Color(0xFF0F0F10),
    Color(0xFF4ADE80), Color(0xFFFBBF24), Color(0xFFF87171),
    Color(0xFFC791F5), Color(0xFF8FD69E), Color(0xFFEDB873), Color(0xFF85C7F7), Color(0xFF75B8FC),
)

private val LocalInk = staticCompositionLocalOf { light }
val ink: Ink @Composable @ReadOnlyComposable get() = LocalInk.current

object Type {
    val page = TextStyle(fontSize = 24.sp, lineHeight = 30.sp, fontWeight = FontWeight.Medium)
    val bar = TextStyle(fontSize = 17.sp, lineHeight = 22.sp, fontWeight = FontWeight.Medium)
    val body = TextStyle(fontSize = 16.sp, lineHeight = 23.sp)
    val row = TextStyle(fontSize = 16.sp, lineHeight = 21.sp)
    val label = TextStyle(fontSize = 15.sp, lineHeight = 20.sp, fontWeight = FontWeight.Medium)
    val small = TextStyle(fontSize = 14.sp, lineHeight = 19.sp)
    val caption = TextStyle(fontSize = 13.sp, lineHeight = 17.sp)
    val code = TextStyle(
        fontSize = 13.sp, lineHeight = 19.sp, fontFamily = FontFamily.Monospace,
        // Every line as tall as the next, wrapped or not.
        lineHeightStyle = LineHeightStyle(LineHeightStyle.Alignment.Center, LineHeightStyle.Trim.None),
    )
}

private fun scheme(i: Ink, isDark: Boolean): ColorScheme = (if (isDark) darkColorScheme() else lightColorScheme()).copy(
    primary = i.primary, onPrimary = i.onPrimary, secondary = i.primary, onSecondary = i.onPrimary,
    background = i.surface1, onBackground = i.text, surface = i.surface1, onSurface = i.text, onSurfaceVariant = i.secondary,
    surfaceContainer = i.surface3, surfaceContainerHigh = i.surface3, surfaceContainerLow = i.surface3, surfaceContainerHighest = i.surface2,
    outline = i.borderStrong, outlineVariant = i.border, error = i.failed, surfaceTint = Color.Transparent,
)

@Composable
fun DiriTheme(isDark: Boolean = isSystemInDarkTheme(), content: @Composable () -> Unit) {
    val i = if (isDark) dark else light
    MaterialTheme(colorScheme = scheme(i, isDark)) {
        CompositionLocalProvider(
            LocalInk provides i,
            LocalContentColor provides i.text,
            LocalTextStyle provides Type.body.copy(color = i.text),
            LocalTextSelectionColors provides TextSelectionColors(i.link, i.link.copy(.3f)),
            content = content,
        )
    }
}
