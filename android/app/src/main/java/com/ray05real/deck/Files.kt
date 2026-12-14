package com.ray05real.deck

import android.content.ClipData
import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.InputStream
import java.nio.ByteBuffer

/** A file on its way to the PC, exactly as it is on this phone. */
class Outgoing(val uri: Uri, val name: String, val size: Long) {
    companion object {
        /** What was chosen, or copied in a file app. A file that doesn't say how big it is, is measured first. */
        suspend fun from(context: Context, uris: List<Uri>): List<Outgoing> = withContext(Dispatchers.IO) {
            uris.mapNotNull { uri ->
                runCatching {
                    var name = ""; var size = -1L
                    context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use {
                        if (it.moveToFirst()) { name = it.getString(0).orEmpty(); if (!it.isNull(1)) size = it.getLong(1) }
                    }
                    if (name.isEmpty()) name = uri.lastPathSegment?.substringAfterLast('/') ?: "File"
                    val ending = MimeTypeMap.getSingleton().getExtensionFromMimeType(context.contentResolver.getType(uri))
                    if ('.' !in name && ending != null) name += ".$ending"
                    if (size <= 0) size = context.contentResolver.openInputStream(uri)!!.use { s -> val buffer = ByteArray(1 shl 16); var n = 0L; while (true) { val got = s.read(buffer); if (got < 0) break; n += got }; n }
                    Outgoing(uri, name, size)
                }.getOrNull()
            }
        }

        fun uris(clip: ClipData) = (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
    }
}

/** Sends files to the PC in pieces, and has them pasted there. The same as in Files.swift. */
class Sender(private val context: Context, private val deck: DeckClient, private val tell: (JSONObject?) -> Unit) {
    var stopped = false

    private fun problem(words: String) = JSONObject().put("ok", false).put("error", words)

    private suspend fun ask(path: String, body: ByteArray, tries: Int = 6): JSONObject? {
        for (attempt in 1..tries) {
            try { return JSONObject(String(deck.request(path, body))) } catch (_: Offline) {} catch (_: org.json.JSONException) {}
            if (stopped || attempt == tries) return null
            delay(600L * attempt)
            runCatching { deck.request("ping", "{}".toByteArray()) }
        }
        return null
    }

    suspend fun send(files: List<Outgoing>): JSONObject {
        stopped = false
        val ids = JSONArray()
        val total = maxOf(1, files.sumOf { it.size })
        var sent = 0L
        suspend fun giveUp(words: String?): JSONObject {
            if (ids.length() > 0) ask("filestop", JSONObject().put("ids", ids).toString().toByteArray(), 1)
            if (stopped) return JSONObject().put("ok", false).put("cancelled", true)
            return problem(if (words == "Unknown request") "Deck on your PC is too old for this. Install the new version there first." else words ?: "The connection to your PC was lost.")
        }
        try {
            runCatching { deck.request("ping", "{}".toByteArray()) }  // the PC only takes big messages in a conversation that's going
            for ((i, file) in files.withIndex()) {
                val what = "Sending ${if (files.size > 1) "${i + 1} of ${files.size}: " else ""}${file.name}"
                fun show() = tell(JSONObject().put("text", what).put("part", sent.toDouble() / total))
                show()
                val start = ask("filestart", JSONObject().put("name", file.name).put("size", file.size).toString().toByteArray()) ?: return giveUp(null)
                if (!start.optBoolean("ok")) return giveUp(start.optString("error"))
                val id = start.getString("id")
                ids.put(id)
                val number = ByteArray(16) { id.substring(it * 2, it * 2 + 2).toInt(16).toByte() }
                val size = minOf(4 shl 20, start.optInt("piece", 1 shl 20))
                val input: InputStream = withContext(Dispatchers.IO) { runCatching { context.contentResolver.openInputStream(file.uri) }.getOrNull() } ?: return giveUp("${file.name} couldn’t be read.")
                input.use {
                    var at = 0L
                    while (at < file.size) {
                        if (stopped) return giveUp(null)
                        val piece = ByteArray(24 + minOf(size.toLong(), file.size - at).toInt())
                        ByteBuffer.wrap(piece).put(number).putLong(at)
                        val whole = withContext(Dispatchers.IO) {
                            runCatching { var n = 24; while (n < piece.size) { val got = input.read(piece, n, piece.size - n); if (got < 0) break; n += got }; n == piece.size }.getOrDefault(false)
                        }
                        if (!whole) return giveUp("${file.name} couldn’t be read.")
                        val answer = ask("filepart", piece) ?: return giveUp(null)
                        if (!answer.optBoolean("ok")) return giveUp(answer.optString("error"))
                        at += piece.size - 24
                        sent += piece.size - 24
                        show()
                    }
                }
            }
            if (stopped) return giveUp(null)
            return ask("files", JSONObject().put("ids", ids).toString().toByteArray(), 1) ?: problem("The connection was lost just before the end. Look in Downloads › Deck on your PC.")
        } finally { tell(null) }
    }
}
