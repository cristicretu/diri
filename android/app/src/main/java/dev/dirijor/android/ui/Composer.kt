package dev.dirijor.android.ui

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp
import dev.dirijor.android.data.Draft

/** The box to write in. What sits under the words is up to the screen. */
@Composable
fun Composer(
    draft: Draft, hint: String, modifier: Modifier = Modifier,
    focus: FocusRequester? = null, tall: Boolean = false, tools: @Composable RowScope.() -> Unit,
) {
    val shape = RoundedCornerShape(22.dp)
    LaunchedEffect(draft) { draft.keep() }
    // A phone on its side has room for one line above the keyboard, so the buttons sit beside it.
    val short = LocalConfiguration.current.screenHeightDp < 480
    val box = modifier.fillMaxWidth().clip(shape).background(ink.surface2).border(1.dp, ink.borderStrong, shape)
    val words = @Composable { at: Modifier ->
        Box(at.heightIn(min = if (tall && !short) 84.dp else 44.dp).padding(start = 16.dp, end = 16.dp, top = 13.dp)) {
            if (draft.field.text.isEmpty()) Text(hint, style = Type.body, color = ink.muted)
            BasicTextField(
                draft.field,
                Modifier.fillMaxWidth().heightIn(min = if (tall && !short) 70.dp else 24.dp).semantics { contentDescription = hint }.let { if (focus != null) it.focusRequester(focus) else it },
                textStyle = Type.body.copy(color = ink.text), cursorBrush = SolidColor(ink.text),
                lineLimits = TextFieldLineLimits.MultiLine(maxHeightInLines = if (short) 2 else 7),
                keyboardOptions = KeyboardOptions(KeyboardCapitalization.Sentences),
            )
        }
    }
    if (short) Row(box.padding(end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        words(Modifier.weight(1f))
        Row(Modifier.weight(1f), Arrangement.spacedBy(2.dp, Alignment.End), Alignment.CenterVertically, tools)
    } else Column(box) {
        words(Modifier.fillMaxWidth())
        Row(Modifier.fillMaxWidth().padding(start = 8.dp, end = 4.dp, bottom = 2.dp), Arrangement.spacedBy(2.dp), Alignment.CenterVertically, tools)
    }
}

/** The one filled button: send, or stop. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun RoundAction(icon: ImageVector?, label: String, enabled: Boolean = true, onHold: (() -> Unit)? = null, onHoldLabel: String? = null, onClick: () -> Unit) {
    Box(
        Modifier.size(48.dp).clip(CircleShape).combinedClickable(enabled, label, Role.Button, onLongClick = onHold, onLongClickLabel = onHoldLabel, onClick = onClick)
            .semantics { contentDescription = label },
        Alignment.Center,
    ) {
        Box(Modifier.size(36.dp).alpha(if (enabled) 1f else .25f).background(ink.primary, CircleShape), Alignment.Center) {
            if (icon != null) Glyph(icon, ink.onPrimary, 18.dp) else Box(Modifier.size(12.dp).background(ink.onPrimary, RoundedCornerShape(3.dp)))
        }
    }
}
