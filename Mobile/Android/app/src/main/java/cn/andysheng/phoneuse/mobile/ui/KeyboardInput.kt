package cn.andysheng.phoneuse.mobile.ui

import android.annotation.SuppressLint
import android.content.Context
import android.text.InputType
import android.view.KeyEvent
import android.view.View
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Modifier
import androidx.compose.ui.viewinterop.AndroidView
import cn.andysheng.phoneuse.remote.RemoteEditingKey

/**
 * Takes this phone's keyboard and sends what it types to the device as a hardware keyboard would:
 * text, and editing keys such as backspace. Like the iPhone's, it asks for a plain Latin keyboard
 * without suggestions; the device's own input method composes, and longer text goes by pasting.
 */
@SuppressLint("ViewConstructor")
class RemoteKeyInputView(context: Context) : View(context) {
    var onText: (String) -> Unit = {}
    var onKey: (RemoteEditingKey) -> Unit = {}
    var onPaste: () -> Unit = {}
    /** The keyboard went away by itself, such as by the system's back gesture. */
    var onDismissed: () -> Unit = {}
    private var wanted = false
    /** Whether the input method showed since the keyboard was wanted; a hardware keyboard shows none. */
    private var imeShown = false

    init {
        isFocusable = true
        isFocusableInTouchMode = true
    }

    private val inputMethods get() = context.getSystemService(InputMethodManager::class.java)

    /** Shows or hides the keyboard. */
    fun setWanted(show: Boolean) {
        if (wanted == show) return
        wanted = show
        imeShown = false
        if (show) {
            requestFocus()
            post { if (wanted) inputMethods.showSoftInput(this, InputMethodManager.SHOW_IMPLICIT) }
        } else {
            inputMethods.hideSoftInputFromWindow(windowToken, 0)
            clearFocus()
        }
    }

    /** The keyboard's visibility changed; a hidden keyboard while wanted means the user closed it. */
    fun imeVisibilityChanged(visible: Boolean) {
        if (visible && wanted) imeShown = true
        if (!visible && wanted && imeShown) {
            wanted = false
            imeShown = false
            clearFocus()
            onDismissed()
        }
    }

    override fun onCheckIsTextEditor(): Boolean = true

    override fun onCreateInputConnection(outAttrs: EditorInfo): InputConnection {
        outAttrs.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD or
            InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        outAttrs.imeOptions = EditorInfo.IME_FLAG_NO_EXTRACT_UI or EditorInfo.IME_FLAG_NO_FULLSCREEN or
            EditorInfo.IME_ACTION_NONE or EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
        outAttrs.initialSelStart = 0
        outAttrs.initialSelEnd = 0
        return Connection()
    }

    private fun type(text: CharSequence) {
        if (text.isEmpty()) return
        // Runs of plain text go together; returns and tabs are keys.
        val run = StringBuilder()
        fun flush() {
            if (run.isNotEmpty()) onText(run.toString())
            run.clear()
        }
        for (char in text) {
            when (char) {
                '\n' -> { flush(); onKey(RemoteEditingKey.ENTER) }
                '\t' -> { flush(); onKey(RemoteEditingKey.TAB) }
                else -> run.append(char)
            }
        }
        flush()
    }

    /** Keys from a hardware keyboard, or ones an input method sends as key events. */
    fun handleKey(event: KeyEvent): Boolean {
        if (event.action != KeyEvent.ACTION_DOWN) return editingKey(event.keyCode) != null
        if ((event.isCtrlPressed || event.isMetaPressed) && event.keyCode == KeyEvent.KEYCODE_V) {
            onPaste()
            return true
        }
        if (event.isCtrlPressed || event.isMetaPressed || event.isAltPressed) return false
        editingKey(event.keyCode)?.let {
            onKey(it)
            return true
        }
        val char = event.unicodeChar
        if (char != 0 && !Character.isISOControl(char)) {
            type(String(Character.toChars(char)))
            return true
        }
        return false
    }

    private fun editingKey(keyCode: Int): RemoteEditingKey? = when (keyCode) {
        KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER -> RemoteEditingKey.ENTER
        KeyEvent.KEYCODE_DEL -> RemoteEditingKey.BACKSPACE
        KeyEvent.KEYCODE_TAB -> RemoteEditingKey.TAB
        KeyEvent.KEYCODE_ESCAPE -> RemoteEditingKey.ESCAPE
        KeyEvent.KEYCODE_DPAD_LEFT -> RemoteEditingKey.LEFT
        KeyEvent.KEYCODE_DPAD_RIGHT -> RemoteEditingKey.RIGHT
        KeyEvent.KEYCODE_DPAD_UP -> RemoteEditingKey.UP
        KeyEvent.KEYCODE_DPAD_DOWN -> RemoteEditingKey.DOWN
        else -> null
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean = handleKey(event) || super.dispatchKeyEvent(event)

    /**
     * Holds nothing but what an input method still composes, so every committed piece of text and
     * every deletion goes straight to the device.
     */
    private inner class Connection : BaseInputConnection(this@RemoteKeyInputView, true) {
        override fun commitText(text: CharSequence, newCursorPosition: Int): Boolean {
            clear()
            type(text)
            return true
        }

        override fun finishComposingText(): Boolean {
            val composing = editable?.let { getComposingSpan(it) }
            super.finishComposingText()
            clear()
            if (composing != null) type(composing)
            return true
        }

        private fun getComposingSpan(editable: android.text.Editable): CharSequence? {
            val start = getComposingSpanStart(editable)
            val end = getComposingSpanEnd(editable)
            if (start < 0 || end < 0 || start == end) return null
            return editable.subSequence(minOf(start, end), maxOf(start, end)).toString()
        }

        override fun deleteSurroundingText(beforeLength: Int, afterLength: Int): Boolean {
            val editable = editable
            if (editable != null && editable.isNotEmpty()) return super.deleteSurroundingText(beforeLength, afterLength)
            repeat(beforeLength.coerceAtMost(64)) { onKey(RemoteEditingKey.BACKSPACE) }
            return true
        }

        override fun sendKeyEvent(event: KeyEvent): Boolean = handleKey(event)

        override fun performEditorAction(editorAction: Int): Boolean {
            onKey(RemoteEditingKey.ENTER)
            return true
        }

        private fun clear() {
            editable?.let {
                removeComposingSpans(it)
                it.clear()
            }
        }
    }
}

/** The keyboard bridge, an invisible view that holds the input method's focus while `shown`. */
@Composable
fun RemoteKeyboard(
    shown: Boolean,
    imeVisible: Boolean,
    onText: (String) -> Unit,
    onKey: (RemoteEditingKey) -> Unit,
    onPaste: () -> Unit,
    onDismissed: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val text by rememberUpdatedState(onText)
    val key by rememberUpdatedState(onKey)
    val paste by rememberUpdatedState(onPaste)
    val dismissed by rememberUpdatedState(onDismissed)
    AndroidView(
        factory = { context ->
            RemoteKeyInputView(context).apply {
                this.onText = { text(it) }
                this.onKey = { key(it) }
                this.onPaste = { paste() }
                this.onDismissed = { dismissed() }
            }
        },
        modifier = modifier,
        update = { view ->
            view.setWanted(shown)
            view.imeVisibilityChanged(imeVisible)
        },
    )
}
