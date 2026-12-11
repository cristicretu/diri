package dev.dirijor.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import dev.dirijor.android.data.MacLink
import dev.dirijor.android.model.str
import dev.dirijor.android.net.enc
import dev.dirijor.android.text.Block
import dev.dirijor.android.text.Markdown
import java.io.IOException

/** A note, to read. Writing one stays on the Mac for now. */
@Composable
fun NoteScreen(link: MacLink, id: String, back: () -> Unit) {
    var blocks by remember { mutableStateOf<List<Block>?>(null) }
    var problem by remember { mutableStateOf("") }
    val session = link.session(id)
    LaunchedEffect(session?.updatedAt, link.connection) {
        try {
            blocks = Markdown.parse(link.api.get("/api/session/${enc(id)}/note").str("markdown"))
            problem = ""
        } catch (e: IOException) {
            problem = "Can’t load this note. ${MacLink.sentence(e)}"
        }
    }
    Column(Modifier.fillMaxSize().background(ink.surface1)) {
        TopBar({ BarTitle(session?.title?.ifBlank { null } ?: "Note") }, back)
        val all = blocks
        when {
            all == null && problem.isEmpty() -> Box(Modifier.fillMaxSize(), Alignment.Center) { Working(size = 20.dp) }
            all == null -> Empty(problem, Modifier.align(Alignment.CenterHorizontally).padding(top = 48.dp))
            all.isEmpty() -> Empty("This note is empty", Modifier.align(Alignment.CenterHorizontally).padding(top = 48.dp))
            else -> LazyColumn(
                Modifier.widthIn(max = COLUMN).fillMaxSize().align(Alignment.CenterHorizontally).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom + WindowInsetsSides.Horizontal)),
                contentPadding = androidx.compose.foundation.layout.PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp),
            ) { items(all) { Prose(it) } }
        }
    }
}
