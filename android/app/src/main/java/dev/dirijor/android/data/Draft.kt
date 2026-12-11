package dev.dirijor.android.data

import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.clearText
import androidx.compose.foundation.text.input.setTextAndPlaceCursorAtEnd
import androidx.compose.runtime.snapshotFlow
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest

/**
 * What is being written. The text field owns the words, so a reply streaming in
 * can never overwrite a letter still on its way from the keyboard.
 */
class Draft(private val notebook: Notebook, private val key: String) {
    val field = TextFieldState(notebook[key])
    val text get() = field.text.toString()

    fun set(words: String) {
        if (words.isEmpty()) field.clearText() else field.setTextAndPlaceCursorAtEnd(words)
        save()
    }

    private fun save() { if (notebook[key] != text) notebook[key] = text }

    /** Saves once the typing pauses, and when the screen goes away. */
    suspend fun keep() = try { snapshotFlow { text }.collectLatest { delay(400); save() } } finally { save() }
}
