package dev.dirijor.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import dev.dirijor.android.data.MacLink
import dev.dirijor.android.model.Sidebar

@Composable
fun SearchScreen(link: MacLink, back: () -> Unit, go: (Screen) -> Unit) {
    var query by rememberSaveable { mutableStateOf("") }
    val found = remember(link.list, query) { Sidebar.search(link.list, query) }
    val names = remember(link.list) { link.list.projects.filter { it.id != "none" }.associate { it.id to it.name } }
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { focus.requestFocus() }
    val now = rememberNow()
    Column(Modifier.fillMaxSize().background(ink.surface1)) {
        TopBar({
            Box(Modifier.weight(1f), Alignment.CenterStart) {
                if (query.isEmpty()) Text("Search sessions", style = Type.body, color = ink.muted)
                BasicTextField(
                    query, { query = it }, Modifier.fillMaxWidth().focusRequester(focus).semantics { contentDescription = "Search sessions" },
                    singleLine = true, textStyle = Type.body.copy(color = ink.text), cursorBrush = SolidColor(ink.text),
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                )
            }
        }, back) { if (query.isNotEmpty()) IconTap(Icons.close, "Clear") { query = "" } }
        if (found.isEmpty()) Empty("No matches", Modifier.align(Alignment.CenterHorizontally).padding(top = 32.dp))
        LazyColumn(
            Modifier.widthIn(max = COLUMN).fillMaxSize().align(Alignment.CenterHorizontally).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal)),
            contentPadding = WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom).asPaddingValues(),
        ) {
            items(found, { it.id }) { s -> SessionRow(link, s, now, where = names[s.projectId].orEmpty(), menu = false) { go(Screen.open(s)) } }
        }
    }
}
