package com.ray05real.deck

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Color
import android.os.SystemClock
import android.text.Editable
import android.text.InputType
import android.text.TextWatcher
import android.view.KeyEvent
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputConnectionWrapper
import android.view.inputmethod.InputMethodManager
import android.widget.EditText
import org.json.JSONArray
import org.json.JSONObject
import kotlin.math.abs

/**
 * The keyboard for typing on the PC. It's an ordinary text box that stays out of sight behind the panel, so the phone's own
 * keyboard works as it does everywhere else: autocorrect, capitals, dictation, swiping, emoji. Every change goes to the
 * panel, which works out what to type on the PC. (The same as Keyboard.swift.)
 */
@SuppressLint("AppCompatCustomView", "ViewConstructor")
class Typer(context: Context, private val tell: (JSONObject) -> Unit) : EditText(context) {
    /** Counts every time the text starts over, so the panel knows which text a change belongs to. */
    private var round = 0
    private var start = ""
    private var starting = false
    /** Where the text cursor was in the text here, and when the text last changed. */
    private var place = 0
    private var typedAt = 0L
    private var strayed = false
    private val keyboard = context.getSystemService(InputMethodManager::class.java)
    private val normal = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE or InputType.TYPE_TEXT_FLAG_CAP_SENTENCES or InputType.TYPE_TEXT_FLAG_AUTO_CORRECT
    private val plain = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD

    init {
        setTextColor(Color.TRANSPARENT)
        setBackgroundColor(Color.TRANSPARENT)
        isCursorVisible = false
        isFocusable = false  // until it's asked for
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        importantForAutofill = IMPORTANT_FOR_AUTOFILL_NO
        inputType = normal
        imeOptions = EditorInfo.IME_FLAG_NO_EXTRACT_UI or EditorInfo.IME_FLAG_NO_FULLSCREEN
        addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, a: Int, b: Int, c: Int) {}
            override fun onTextChanged(s: CharSequence?, a: Int, b: Int, c: Int) {}
            override fun afterTextChanged(s: Editable) {
                if (starting) return
                typedAt = SystemClock.uptimeMillis()
                place = s.length
                tell(JSONObject().put("text", s.toString()).put("round", round).put("start", start))
                if ('\n' in s || s.length > 4000) post { clear("") }
            }
        })
    }

    fun open(options: JSONObject) {
        val wanted = if (options.optBoolean("autocorrect", true)) normal else plain
        if (inputType != wanted) inputType = wanted
        isFocusable = true
        isFocusableInTouchMode = true
        requestFocus()
        clear(options.optString("start"))
        post { keyboard.showSoftInput(this, 0) }
    }

    /** Start over with an empty text. A "start" of ", " makes the keyboard see the middle of a sentence. */
    fun clear(start: String) {
        round++
        this.start = start
        strayed = false
        starting = true
        setText(start)
        setSelection(start.length)
        place = start.length
        starting = false
        if (hasFocus()) keyboard.restartInput(this)
    }

    fun close() {
        keyboard.hideSoftInputFromWindow(windowToken, 0)
        clearFocus()
        isFocusable = false
    }

    private fun key(name: String, vararg mods: String) = tell(JSONObject().put("key", name).put("mods", JSONArray(mods.toList())))
    private fun arrows(x: Int = 0, y: Int = 0) = tell(JSONObject().put("arrows", JSONObject().put("x", x).put("y", y)))

    /** Typing after the cursor was moved: start over from there. */
    private fun startOver() {
        if (!strayed) return
        tell(JSONObject().put("arrows", JSONObject().put("end", true)))
        clear(", ")
    }

    override fun onCreateInputConnection(info: EditorInfo): InputConnection? {
        val own = super.onCreateInputConnection(info) ?: return null
        return object : InputConnectionWrapper(own, true) {
            override fun commitText(words: CharSequence, position: Int): Boolean { startOver(); return super.commitText(words, position) }
            override fun setComposingText(words: CharSequence, position: Int): Boolean { startOver(); return super.setComposingText(words, position) }
            override fun deleteSurroundingText(before: Int, after: Int): Boolean {
                startOver()
                // With nothing left here, there may still be something to delete on the PC.
                if (text.isEmpty() && before > 0) { repeat(before) { key("backspace") }; return true }
                return super.deleteSurroundingText(before, after)
            }
            override fun sendKeyEvent(event: KeyEvent): Boolean = handle(event) || super.sendKeyEvent(event)
        }
    }

    /** Keys that mean something else than typing: from this phone's keyboard, or from a real one that's attached. */
    private fun handle(event: KeyEvent): Boolean {
        val control = event.isCtrlPressed || event.isMetaPressed
        val name = SPECIAL[event.keyCode] ?: if (control && event.keyCode in KeyEvent.KEYCODE_A..KeyEvent.KEYCODE_Z) ('a' + (event.keyCode - KeyEvent.KEYCODE_A)).toString()
            else if (event.keyCode == KeyEvent.KEYCODE_DEL && (text.isEmpty() || strayed)) "backspace" else return false
        if (event.action != KeyEvent.ACTION_DOWN) return true
        val mods = listOfNotNull("ctrl".takeIf { control }, "alt".takeIf { event.isAltPressed }, "shift".takeIf { event.isShiftPressed })
        when {
            mods.isEmpty() && name == "left" -> { arrows(-1); strayed = true }
            mods.isEmpty() && name == "right" -> { arrows(1); strayed = true }
            mods.isEmpty() && name == "up" -> { arrows(0, -1); strayed = true }
            mods.isEmpty() && name == "down" -> { arrows(0, 1); strayed = true }
            name == "backspace" -> { startOver(); key(name) }
            else -> key(name, *mods.toTypedArray())
        }
        return true
    }
    override fun onKeyDown(code: Int, event: KeyEvent): Boolean = handle(event) || super.onKeyDown(code, event)
    override fun onKeyUp(code: Int, event: KeyEvent): Boolean = handle(event) || super.onKeyUp(code, event)

    /** Sliding over the space bar moves the cursor in the text here. Pass on how far, so the one on the PC goes along.
        What happens around typing is the keyboard at work, though: then the cursor belongs at the end. */
    override fun onSelectionChanged(from: Int, to: Int) {
        super.onSelectionChanged(from, to)
        @Suppress("SENSELESS_COMPARISON") if (keyboard == null || starting || from != to) return  // (this is called while being made, too)
        post {
            val now = selectionStart
            if (starting || now != selectionEnd || now == place || now < 0 || SystemClock.uptimeMillis() - typedAt < 600) return@post
            val between = text.substring(minOf(now, place), minOf(text.length, maxOf(now, place)))
            val steps = between.codePointCount(0, between.length)
            arrows(if (now < place) -abs(steps) else abs(steps))
            place = now
            strayed = now != text.length
        }
    }

    private companion object {
        val SPECIAL = mapOf(KeyEvent.KEYCODE_ESCAPE to "esc", KeyEvent.KEYCODE_TAB to "tab", KeyEvent.KEYCODE_DPAD_LEFT to "left", KeyEvent.KEYCODE_DPAD_RIGHT to "right",
            KeyEvent.KEYCODE_DPAD_UP to "up", KeyEvent.KEYCODE_DPAD_DOWN to "down", KeyEvent.KEYCODE_FORWARD_DEL to "delete", KeyEvent.KEYCODE_MOVE_HOME to "home",
            KeyEvent.KEYCODE_MOVE_END to "end", KeyEvent.KEYCODE_PAGE_UP to "pageup", KeyEvent.KEYCODE_PAGE_DOWN to "pagedown") +
            (0..11).associate { KeyEvent.KEYCODE_F1 + it to "f${it + 1}" }
    }
}
