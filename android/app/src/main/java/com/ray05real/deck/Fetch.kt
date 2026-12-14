package com.ray05real.deck

import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream

/** The other way: what's copied on the PC comes to this phone's clipboard. Files can be saved, too: photos and videos in the
    gallery, everything else in Downloads. Nothing of that is lost if Deck is deleted. (The same as Fetch.swift.) */
class Fetcher(private val context: Context, private val deck: DeckClient, private val sender: Sender, private val tell: (JSONObject?) -> Unit) {
    var files = listOf<File>(); private set
    private val place = File(context.cacheDir, "from-the-pc")

    private fun problem(words: String) = JSONObject().put("ok", false).put("error", words)

    private suspend fun ask(path: String, body: JSONObject, tries: Int): ByteArray? {
        for (attempt in 1..tries) {
            try { return deck.request(path, body.toString().toByteArray()) } catch (_: Offline) {}
            if (sender.stopped || attempt == tries) return null
            delay(600L * attempt)
        }
        return null
    }

    private fun safe(name: String) = name.replace(Regex("[/\\\\:*?\"<>|\\x00-\\x1f]"), "-").trim().takeLast(180).let { if (it.isEmpty() || it.startsWith(".")) "File$it" else it }

    suspend fun get(): JSONObject {
        sender.stopped = false
        files = emptyList()
        withContext(Dispatchers.IO) { place.deleteRecursively() }
        val board = context.getSystemService(ClipboardManager::class.java)
        try {
            tell(JSONObject().put("text", "Asking your PC…").put("part", 0))
            val offer = ask("copied", JSONObject(), 2)?.let { JSONObject(String(it)) } ?: return problem("Can’t reach your PC.")
            if (!offer.optBoolean("ok")) return problem(offer.optString("error").let { if (it == "Unknown request") "Deck on your PC is too old for this. Install the new version there first." else it })
            if (offer.has("text")) {
                board.setPrimaryClip(ClipData.newPlainText("From your PC", offer.getString("text")))
                return JSONObject().put("ok", true).put("text", "")
            }
            val offered = offer.getJSONArray("files").let { all -> (0 until all.length()).map { all.getJSONObject(it) } }
            val total = offered.sumOf { it.getLong("size") }
            if (total * 2 + 200_000_000 > context.cacheDir.usableSpace) return problem("There isn’t enough free space on this phone for that.")
            val got = mutableListOf<File>()
            var done = 0L
            val wrong = download(offered, maxOf(1, total), got) { done += it; done }
            ask("copieddone", JSONObject().put("ids", JSONArray(offered.map { it.getString("id") })), 1)
            if (sender.stopped || wrong != null) {
                withContext(Dispatchers.IO) { place.deleteRecursively() }
                return if (sender.stopped) JSONObject().put("ok", false).put("cancelled", true) else problem(wrong!!)
            }
            files = got
            // Other apps may read exactly these files, when you paste them there.
            val clip = ClipData.newUri(context.contentResolver, got[0].name, uri(got[0]))
            got.drop(1).forEach { clip.addItem(context.contentResolver, ClipData.Item(uri(it))) }
            board.setPrimaryClip(clip)
            return JSONObject().put("ok", true).put("files", JSONArray(got.map { it.name })).put("clipboard", true)
        } finally { tell(null) }
    }

    private suspend fun download(offered: List<JSONObject>, total: Long, got: MutableList<File>, count: (Long) -> Long): String? {
        for ((i, one) in offered.withIndex()) {
            val name = safe(one.getString("name")); val size = one.getLong("size")
            val target = File(File(place, i.toString()).apply { mkdirs() }, name)
            val what = "Getting ${if (offered.size > 1) "${i + 1} of ${offered.size}: " else ""}$name"
            tell(JSONObject().put("text", what).put("part", count(0).toDouble() / total))
            FileOutputStream(target).use { out ->
                var at = 0L
                while (at < size) {
                    if (sender.stopped) return null
                    val answer = ask("copiedpart", JSONObject().put("id", one.getString("id")).put("at", at), 6) ?: return if (sender.stopped) null else "The connection to your PC was lost."
                    if (answer.isEmpty() || answer[0].toInt() != 1) return runCatching { JSONObject(String(answer, 1, answer.size - 1)).getString("error") }.getOrDefault("That didn’t work.")
                    val length = answer.size - 1
                    if (length == 0 || at + length > size) return "$name couldn’t be saved."
                    withContext(Dispatchers.IO) { out.write(answer, 1, length) }
                    at += length
                    tell(JSONObject().put("text", what).put("part", count(length.toLong()).toDouble() / total))
                }
            }
            got += target
        }
        return null
    }

    private fun uri(file: File): Uri = FileProvider.getUriForFile(context, context.packageName + ".files", file)
    private fun type(file: File) = MimeTypeMap.getSingleton().getMimeTypeFromExtension(file.extension.lowercase()) ?: "application/octet-stream"

    suspend fun save(): JSONObject = withContext(Dispatchers.IO) {
        if (files.isEmpty()) return@withContext problem("That isn’t here anymore. Press the button again.")
        if (Build.VERSION.SDK_INT < 29) return@withContext problem("This phone’s Android is too old to save it this way. Use Share instead.")
        var gallery = 0; var downloads = 0
        for (file in files) {
            val type = type(file)
            val media = when { type.startsWith("image/") -> MediaStore.Images.Media.EXTERNAL_CONTENT_URI to Environment.DIRECTORY_PICTURES
                type.startsWith("video/") -> MediaStore.Video.Media.EXTERNAL_CONTENT_URI to Environment.DIRECTORY_MOVIES
                else -> null }
            if (media != null && put(file, type, media.first, media.second)) gallery++
            else if (put(file, type, MediaStore.Downloads.EXTERNAL_CONTENT_URI, Environment.DIRECTORY_DOWNLOADS)) downloads++
            else return@withContext problem("${file.name} couldn’t be saved.")
        }
        val said = listOfNotNull(if (gallery == 1) "Saved in your gallery." else if (gallery > 1) "$gallery saved in your gallery." else null,
            if (downloads == 1) "Saved in Downloads › Deck." else if (downloads > 1) "$downloads saved in Downloads › Deck." else null)
        JSONObject().put("ok", true).put("said", said.joinToString(" "))
    }

    private fun put(file: File, type: String, where: Uri, folder: String): Boolean {
        val about = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, file.name)
            put(MediaStore.MediaColumns.MIME_TYPE, type)
            put(MediaStore.MediaColumns.RELATIVE_PATH, "$folder/Deck")
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val made = runCatching { context.contentResolver.insert(where, about) }.getOrNull() ?: return false
        return runCatching {
            context.contentResolver.openOutputStream(made)!!.use { out -> file.inputStream().use { it.copyTo(out, 1 shl 20) } }
            context.contentResolver.update(made, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null)
        }.onFailure { context.contentResolver.delete(made, null, null) }.isSuccess
    }

    /** What to open for sharing, or null if there's nothing. */
    fun share(): Intent? {
        if (files.isEmpty()) return null
        val uris = ArrayList(files.map(::uri))
        val types = files.map(::type).distinct()
        val send = if (uris.size == 1) Intent(Intent.ACTION_SEND).putExtra(Intent.EXTRA_STREAM, uris[0]) else Intent(Intent.ACTION_SEND_MULTIPLE).putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
        send.type = types.singleOrNull() ?: "*/*"
        send.clipData = ClipData.newUri(context.contentResolver, files[0].name, uris[0]).apply { uris.drop(1).forEach { addItem(ClipData.Item(it)) } }
        send.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        return Intent.createChooser(send, null)
    }
}
