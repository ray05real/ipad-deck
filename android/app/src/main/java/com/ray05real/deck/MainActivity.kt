package com.ray05real.deck

import android.annotation.SuppressLint
import android.app.AlertDialog
import android.content.ClipboardManager
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.Rect
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.util.TypedValue
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.View
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.view.WindowManager
import android.webkit.*
import android.widget.*
import androidx.activity.addCallback
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.json.JSONObject

/** Shows the panel that came from the PC. The panel can't reach the network itself: it can only ask this app to pass things
    on to the PC, which goes through the encrypted connection. Before that, this adds the phone to the PC. */
class MainActivity : AppCompatActivity() {
    private lateinit var vault: Vault
    private lateinit var deck: DeckClient
    private lateinit var root: FrameLayout
    private lateinit var web: WebView
    private lateinit var typer: Typer
    private lateinit var page: LinearLayout
    private var shown: String? = null
    private var scanning = false
    private var told = ""
    private var choosing: ValueCallback<Array<Uri>>? = null
    private var picked: CompletableDeferred<List<Uri>>? = null
    private lateinit var sender: Sender
    private lateinit var fetcher: Fetcher
    private var allowed: CompletableDeferred<Boolean>? = null

    private val camera = registerForActivityResult(ScanContract()) { result -> result.contents?.let(::use) }
    private val picture = registerForActivityResult(ActivityResultContracts.GetContent()) { uri -> choosing?.onReceiveValue(uri?.let { arrayOf(it) } ?: emptyArray()); choosing = null }
    private val files = registerForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { picked?.complete(it) }
    private val ask = registerForActivityResult(ActivityResultContracts.RequestPermission()) { allowed?.complete(it) }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        vault = Vault(this)
        deck = DeckClient(vault, lifecycleScope)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)  // a button panel should stay lit while it's on screen
        WindowCompat.setDecorFitsSystemWindows(window, false)
        turn(vault.turn)
        root = FrameLayout(this).apply { setBackgroundColor(Color.parseColor("#0B0D12")) }
        typer = Typer(this) { event -> run("window.deckKeyboard?.($event)") }
        web = panel()
        sender = Sender(this, deck) { what -> run("window.deckSending?.(${what ?: "null"})") }
        fetcher = Fetcher(this, deck, sender) { what -> run("window.deckSending?.(${what ?: "null"})") }
        // Sliding from the edge of the trackpad moves the mouse; it isn't Android's gesture for going back.
        if (Build.VERSION.SDK_INT >= 29) web.addOnLayoutChangeListener { v, _, _, _, _, _, _, _, _ -> v.systemGestureExclusionRects = listOf(Rect(0, 0, v.width, v.height)) }
        page = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; gravity = Gravity.CENTER; setPadding(dp(28), dp(28), dp(28), dp(28)) }
        root.addView(typer, FrameLayout.LayoutParams(dp(280), dp(48), Gravity.TOP))
        root.addView(web, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
        root.addView(page, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
        setContentView(root)
        hideBars()
        ViewCompat.setOnApplyWindowInsetsListener(root) { _, insets -> fit(insets); WindowInsetsCompat.CONSUMED }
        onBackPressedDispatcher.addCallback(this) {
            if (typer.hasFocus()) typer.close()
            else if (web.visibility == View.VISIBLE) web.evaluateJavascript("window.deckBack ? window.deckBack() : false") { if (it != "true") moveTaskToBack(true) }
            else moveTaskToBack(true)
        }
        deck.changed = ::show
        show()
        lifecycleScope.launch { repeatOnLifecycle(Lifecycle.State.RESUMED) { deck.run() } }
        open(intent)
    }

    override fun onNewIntent(intent: Intent) { super.onNewIntent(intent); open(intent) }
    override fun onWindowFocusChanged(has: Boolean) { super.onWindowFocusChanged(has); if (has) hideBars() }

    private fun dp(n: Int) = (n * resources.displayMetrics.density).toInt()
    private fun hideBars() = WindowInsetsControllerCompat(window, root).run {
        systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        hide(WindowInsetsCompat.Type.systemBars())
    }

    /** Room for the camera's notch, and for the keyboard. */
    private fun fit(insets: WindowInsetsCompat) {
        val notch = insets.getInsets(WindowInsetsCompat.Type.displayCutout())
        root.setPadding(notch.left, notch.top, notch.right, notch.bottom)
        val height = maxOf(0, insets.getInsets(WindowInsetsCompat.Type.ime()).bottom - notch.bottom)
        val open = insets.isVisible(WindowInsetsCompat.Type.ime()) && height > 0
        val ours = typer.hasFocus()
        // The panel makes room itself for the keyboard that types on the PC. For its own text boxes, the page gets smaller.
        val margin = if (open && !ours) height else 0
        (web.layoutParams as FrameLayout.LayoutParams).let { if (it.bottomMargin != margin) { it.bottomMargin = margin; web.layoutParams = it } }
        if (ours && !open && told.startsWith("true")) typer.close()  // it was closed by hand
        reading(!(ours && open))
        val now = "${ours && open}:${if (ours && open) height / resources.displayMetrics.density else 0f}"
        if (now != told) {
            told = now
            run("window.deckKeyboard?.({open:${ours && open},covers:${now.substringAfter(':')}})")
        }
        if (!open) hideBars()
    }
    /** While typing on the PC, touching the panel mustn't take the keyboard away. */
    private fun reading(can: Boolean) { if (web.isFocusable != can) { web.isFocusable = can; web.isFocusableInTouchMode = can } }

    // ---------------------------------------------------------------- The panel
    private fun run(script: String) = web.evaluateJavascript(script, null)

    @SuppressLint("SetJavaScriptEnabled", "ClickableViewAccessibility")
    private fun panel() = WebView(this).apply {
        setBackgroundColor(Color.parseColor("#0B0D12"))
        overScrollMode = View.OVER_SCROLL_NEVER
        isVerticalScrollBarEnabled = false
        isHorizontalScrollBarEnabled = false
        isLongClickable = false
        setOnLongClickListener { true }
        isHapticFeedbackEnabled = true
        settings.run {
            javaScriptEnabled = true
            blockNetworkLoads = true  // everything goes through the encrypted connection
            allowFileAccess = false
            allowContentAccess = true
            textZoom = 100
            setSupportZoom(false)
        }
        addJavascriptInterface(Bridge(), "DeckAndroid")
        webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest) = true  // the panel is one page
            override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean { recreate(); return true }
        }
        webChromeClient = object : WebChromeClient() {
            override fun onShowFileChooser(view: WebView, answer: ValueCallback<Array<Uri>>, params: FileChooserParams): Boolean {
                choosing?.onReceiveValue(null)
                choosing = answer
                picture.launch("image/*")
                return true
            }
        }
    }

    inner class Bridge {
        @JavascriptInterface fun post(id: Int, message: String) {
            lifecycleScope.launch {
                val answer = runCatching { handle(JSONObject(message)) }
                run("window.deckReply($id, ${JSONObject.quote(answer.getOrDefault(""))}, ${answer.isFailure})")
            }
        }
    }

    private suspend fun handle(m: JSONObject): String = when {
        m.has("haptic") -> { web.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY); "" }
        m.has("keyboard") -> {
            when (m.getString("keyboard")) { "open" -> typer.open(m); "clear" -> typer.clear(m.optString("start")); else -> typer.close() }
            ViewCompat.requestApplyInsets(root)
            ""
        }
        m.has("turn") -> { m.getString("turn").takeIf { it.isNotEmpty() }?.let { vault.turn = it; turn(it) }; vault.turn }
        m.has("paste") -> paste()
        m.has("pick") -> {
            val waiting = CompletableDeferred<List<Uri>>().also { picked?.complete(emptyList()); picked = it }
            files.launch(if (m.getString("pick") == "photos") arrayOf("image/*", "video/*") else arrayOf("*/*"))
            val chosen = waiting.await()
            if (chosen.isEmpty()) JSONObject().put("ok", false).put("cancelled", true).toString() else send(chosen)
        }
        m.has("fetch") -> fetcher.get().toString()
        m.has("got") -> when (m.getString("got")) {
            "save" -> fetcher.save().toString()
            else -> {
                val sheet = fetcher.share()
                if (sheet != null) startActivity(sheet)
                (if (sheet != null) JSONObject().put("ok", true).put("cancelled", true) else JSONObject().put("ok", false).put("error", "That isn’t here anymore. Press the button again.")).toString()
            }
        }
        m.has("stopSending") -> { sender.stopped = true; "" }
        m.has("scan") -> { scanning = true; typer.close(); show(); "" }
        else -> String(deck.request(m.getString("path").also { path -> require(path.isNotEmpty() && path.all { it in 'a'..'z' }) }, m.getString("body").toByteArray()))
    }

    private suspend fun paste(): String {
        if (checkSelfPermission(Clipboard.permission) != PackageManager.PERMISSION_GRANTED && !getPreferences(MODE_PRIVATE).getBoolean("asked", false)) {
            getPreferences(MODE_PRIVATE).edit().putBoolean("asked", true).apply()
            allowed = CompletableDeferred<Boolean>().also { ask.launch(Clipboard.permission); it.await() }
            delay(600)  // until Deck is in front again: only then it may see what's copied
        }
        val copied = Clipboard.read(this, vault)
        if (copied.has("error")) return copied.put("ok", false).toString()
        if (copied.has("files")) return send(getSystemService(ClipboardManager::class.java).primaryClip?.let(Outgoing::uris).orEmpty())
        return runCatching {
            deck.request("ping", "{}".toByteArray())  // the PC only takes big messages in a conversation that's going
            String(deck.request("paste", copied.toString().toByteArray()))
        }.getOrDefault("""{"ok":false,"error":"Can’t reach your PC."}""")
    }

    private suspend fun send(uris: List<Uri>): String {
        run("window.deckSending?.({text:'Getting it ready…',part:0})")
        val files = Outgoing.from(this, uris)
        if (files.isEmpty()) { run("window.deckSending?.(null)"); return JSONObject().put("ok", false).put("error", "That couldn’t be read.").toString() }
        return sender.send(files).toString()
    }

    /** Deck's own orientation lock, which also works sideways. */
    private fun turn(way: String) {
        requestedOrientation = when (way) {
            "up" -> ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
            "right" -> ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE
            "left" -> ActivityInfo.SCREEN_ORIENTATION_REVERSE_LANDSCAPE
            else -> ActivityInfo.SCREEN_ORIENTATION_FULL_USER
        }
    }

    // ---------------------------------------------------------------- What's on screen
    private fun show() {
        val html = deck.html
        val ready = deck.pairing != null && !scanning && !deck.removed && html != null
        web.visibility = if (ready) View.VISIBLE else View.INVISIBLE
        page.visibility = if (ready) View.GONE else View.VISIBLE
        if (ready) {
            if (html != shown) {
                shown = html
                told = ""
                typer.close()
                web.loadDataWithBaseURL("https://deck.invalid/", html!!.replaceFirst("<head>", "<head>$BRIDGE"), "text/html", "utf-8", null)
            }
            return
        }
        page.removeAllViews()
        if (deck.pairing == null || scanning || deck.removed) pairing() else waiting()
    }

    private fun words(text: String, size: Float, color: String = "#F3F5F9", gap: Int = 14) = TextView(this).apply {
        this.text = text
        setTextColor(Color.parseColor(color))
        setTextSize(TypedValue.COMPLEX_UNIT_SP, size)
        gravity = Gravity.CENTER
        page.addView(this, LinearLayout.LayoutParams(WRAP_CONTENT, WRAP_CONTENT).apply { bottomMargin = dp(gap) })
    }
    private fun button(text: String, act: () -> Unit) = Button(this).apply {
        this.text = text
        isAllCaps = false
        setOnClickListener { act() }
        page.addView(this, LinearLayout.LayoutParams(WRAP_CONTENT, WRAP_CONTENT).apply { bottomMargin = dp(8) })
    }

    private fun pairing() {
        words("Connect to your PC", 26f)
        if (deck.removed && !scanning) words("This phone was removed on your PC. Scan a new code to add it again.", 15f, "#FBBF24")
        words("On your PC, double-click Deck on the desktop and click “Show the code”. Then scan it with this phone.", 16f, "#8B93A7", 22)
        button("Scan the code") { camera.launch(ScanOptions().setDesiredBarcodeFormats(ScanOptions.QR_CODE).setOrientationLocked(false).setBeepEnabled(false).setPrompt("Point the camera at the code on your PC")) }
        button("Paste the link instead") {
            val box = EditText(this).apply { hint = "ipaddeck://…" }
            AlertDialog.Builder(this).setTitle("Paste the link").setView(box).setPositiveButton("Connect") { _, _ -> use(box.text.toString()) }.setNegativeButton("Cancel", null).show()
        }
        if (scanning && deck.pairing != null) button("Cancel") { scanning = false; show() }
    }

    private fun waiting() {
        when (deck.status) {
            DeckClient.Status.OFFLINE -> {
                words("Can’t reach your PC", 22f)
                words("Make sure your PC is on and on the same Wi-Fi as this phone. This screen connects by itself.", 16f, "#8B93A7", 22)
                button("Scan a new code") { scanning = true; show() }
            }
            DeckClient.Status.SEARCHING -> { page.addView(ProgressBar(this)); words("Looking for your PC on the Wi-Fi…", 16f, "#8B93A7") }
            else -> page.addView(ProgressBar(this))
        }
    }

    /** The phone's own camera can open the code, too. Ask first, in case it came from somewhere else. */
    private fun open(intent: Intent?) {
        val link = intent?.takeIf { it.action == Intent.ACTION_VIEW }?.dataString ?: return
        val code = PairingCode.from(link) ?: return
        intent.action = null
        AlertDialog.Builder(this).setTitle("Connect to this PC?").setMessage("${code.pc}. Only do this if you just scanned the code on your own PC’s screen.")
            .setPositiveButton("Connect") { _, _ -> use(link) }.setNegativeButton("Cancel", null).show()
    }

    private fun use(link: String) {
        val code = PairingCode.from(link)
        if (code == null) { tell("That isn’t the code to connect. Use the one under “2. Connect” on your PC."); return }
        page.removeAllViews()
        page.addView(ProgressBar(this))
        words("Connecting…", 16f)
        lifecycleScope.launch {
            val problem = deck.pair(code)
            if (problem == null) scanning = false else tell(problem)
            show()
        }
    }
    private fun tell(text: String) { AlertDialog.Builder(this).setMessage(text).setPositiveButton("OK", null).show() }

    private companion object {
        /** Makes this app look the same to the panel as the iPhone app. */
        const val BRIDGE = """<script>window.deckApp={keyboard:1,paste:1,files:1,fetch:1,turn:1,name:'Android'};(()=>{let n=0;const waiting=new Map();
window.deckReply=(id,answer,failed)=>{const w=waiting.get(id);waiting.delete(id);if(w)failed?w[1](new Error('offline')):w[0](answer)};
window.webkit={messageHandlers:{deck:{postMessage:(m)=>new Promise((yes,no)=>{waiting.set(++n,[yes,no]);DeckAndroid.post(n,JSON.stringify(m))})}}}})();</script>"""
    }
}
