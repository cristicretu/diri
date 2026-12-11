package dev.dirijor.android.ui

import androidx.activity.compose.BackHandler
import androidx.activity.compose.LocalActivity
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.material3.Snackbar
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.unit.dp
import androidx.core.view.WindowCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import dev.dirijor.android.data.AppModel
import dev.dirijor.android.model.Session
import dev.dirijor.android.model.Surface
import kotlinx.coroutines.launch

/** Where someone is. Kept as plain text, so Android can put them back there. */
sealed interface Screen {
    data object List : Screen
    data object Search : Screen
    data object Connect : Screen
    data class New(val project: String) : Screen
    data class Chat(val id: String) : Screen
    data class Terminal(val id: String) : Screen
    data class Note(val id: String) : Screen
    data class Changes(val id: String) : Screen

    fun save(): String = when (this) {
        List -> "list:"; Search -> "search:"; Connect -> "connect:"
        is New -> "new:$project"; is Chat -> "chat:$id"; is Terminal -> "term:$id"; is Note -> "note:$id"; is Changes -> "changes:$id"
    }

    companion object {
        fun load(s: String): Screen {
            val rest = s.substringAfter(':')
            return when (s.substringBefore(':')) {
                "search" -> Search; "connect" -> Connect; "new" -> New(rest); "chat" -> Chat(rest); "term" -> Terminal(rest); "note" -> Note(rest); "changes" -> Changes(rest); else -> List
            }
        }

        fun open(s: Session): Screen = when (s.surface) { Surface.Chat -> Chat(s.id); Surface.Terminal -> Terminal(s.id); Surface.Note -> Note(s.id) }
    }
}

@Composable
fun App(app: AppModel) {
    var stack by rememberSaveable { mutableStateOf(listOf("list:")) }
    val snack = remember { SnackbarHostState() }
    val scope = rememberCoroutineScope()
    val keyboard = LocalFocusManager.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val link = app.link
    // The live stream lives exactly as long as the app is on screen.
    LaunchedEffect(link) { if (link != null) lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) { link.run() } }

    val say: (String) -> Unit = { words -> scope.launch { snack.currentSnackbarData?.dismiss(); snack.showSnackbar(words) } }
    val back: () -> Unit = { keyboard.clearFocus(); if (stack.size > 1) stack = stack.dropLast(1) }
    val go: (Screen) -> Unit = { to -> keyboard.clearFocus(); if (stack.last() != to.save()) stack = stack + to.save() }

    if (link == null) {
        Bars(dark = isSystemInDarkTheme())
        ConnectScreen(app, null) { stack = listOf("list:") }
        return
    }
    BackHandler(stack.size > 1, back)
    val current = Screen.load(stack.last())
    Bars(dark = isSystemInDarkTheme() || current is Screen.Terminal)
    Box(Modifier.fillMaxSize().background(ink.surface1)) {
        val holder = rememberSaveableStateHolder()
        AnimatedContent(
            stack,
            transitionSpec = {
                val deeper = targetState.size >= initialState.size
                val time = tween<Float>(180)
                (fadeIn(time) + slideInHorizontally(tween(180)) { if (deeper) it / 10 else -it / 10 }) togetherWith
                    (fadeOut(tween(90)) + slideOutHorizontally(tween(180)) { if (deeper) -it / 10 else it / 10 })
            },
            contentKey = { "${it.size}/${it.last()}" }, label = "screen",
        ) { at ->
            val key = at.last()
            holder.SaveableStateProvider("${at.size}/$key") {
                when (val s = Screen.load(key)) {
                    Screen.List -> ListScreen(app, link, say, go)
                    Screen.Search -> SearchScreen(link, back) { stack = stack.dropLast(1) + it.save() }
                    Screen.Connect -> ConnectScreen(app, back) { stack = listOf("list:") }
                    is Screen.New -> NewScreen(app, link, s.project, say, back) { to -> keyboard.clearFocus(); stack = stack.dropLast(1) + to.save() }
                    is Screen.Chat -> ChatScreen(link, s.id, say, back, go)
                    is Screen.Terminal -> TerminalScreen(link, s.id, say, back, go)
                    is Screen.Note -> NoteScreen(link, s.id, back)
                    is Screen.Changes -> ChangesScreen(link, s.id, back)
                }
            }
        }
        SnackbarHost(snack, Modifier.align(Alignment.BottomCenter).windowInsetsPadding(WindowInsets.safeDrawing).padding(bottom = 72.dp)) {
            Snackbar(it, containerColor = ink.primary, contentColor = ink.onPrimary)
        }
    }
}

/** Light or dark clock and battery, to suit what is behind them. */
@Composable
fun Bars(dark: Boolean) {
    val window = LocalActivity.current?.window ?: return
    val before = isSystemInDarkTheme()
    DisposableEffect(dark) {
        val bars = WindowCompat.getInsetsController(window, window.decorView)
        fun set(dark: Boolean) { bars.isAppearanceLightStatusBars = !dark; bars.isAppearanceLightNavigationBars = !dark }
        set(dark)
        onDispose { set(before) }
    }
}
