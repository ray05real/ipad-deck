package com.ray05real.deck

import android.Manifest
import android.content.ClipboardManager
import android.content.ContentUris
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.util.Base64
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.zip.Deflater
import java.util.zip.DeflaterOutputStream

/** What's copied on this phone, or a screenshot that was just taken, ready to be pasted on the PC. It's only read when you
    press the button for it. */
object Clipboard {
    val permission = if (Build.VERSION.SDK_INT >= 33) Manifest.permission.READ_MEDIA_IMAGES else Manifest.permission.READ_EXTERNAL_STORAGE

    /** Either something to send, or (as "error") what to tell you instead. "files" means: send what's copied as files. */
    suspend fun read(context: Context, vault: Vault): JSONObject {
        val board = context.getSystemService(ClipboardManager::class.java)
        val clip = runCatching { board.primaryClip }.getOrNull()?.takeIf { it.itemCount > 0 }
        val copied = clip?.description?.timestamp ?: 0
        newestScreenshot(context)?.let { (id, taken, uri) ->
            if (id != vault.sentScreenshot && taken > copied) picture(context, uri)?.let { vault.sentScreenshot = id; return it }
        }
        val item = clip?.getItemAt(0) ?: return problem("There’s nothing copied on this phone yet. Take a screenshot, or copy a text, a link or a picture first.")
        item.uri?.takeIf { it.scheme == "content" }?.let { uri ->
            val single = clip.itemCount == 1 && context.contentResolver.getType(uri)?.startsWith("image/") == true
            return (if (single) picture(context, uri) else null) ?: JSONObject().put("files", true)
        }
        val text = item.coerceToText(context)?.toString().orEmpty()
        return if (text.isEmpty()) problem("There’s nothing copied on this phone yet.") else JSONObject().put("text", text)
    }

    private fun problem(text: String) = JSONObject().put("error", text)

    /** A screenshot of the last five minutes: its number, when it was taken, and where it is. */
    private suspend fun newestScreenshot(context: Context): Triple<Long, Long, Uri>? = withContext(Dispatchers.IO) {
        if (context.checkSelfPermission(permission) != PackageManager.PERMISSION_GRANTED) return@withContext null
        val where = if (Build.VERSION.SDK_INT >= 29) MediaStore.Images.Media.RELATIVE_PATH else MediaStore.Images.Media.DATA
        runCatching {
            context.contentResolver.query(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, arrayOf(MediaStore.Images.Media._ID, MediaStore.Images.Media.DATE_ADDED),
                "${MediaStore.Images.Media.DATE_ADDED} > ? AND $where LIKE ?", arrayOf((System.currentTimeMillis() / 1000 - 300).toString(), "%creenshot%"),
                "${MediaStore.Images.Media.DATE_ADDED} DESC")?.use {
                if (it.moveToFirst()) Triple(it.getLong(0), it.getLong(1) * 1000 + 999, ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, it.getLong(0))) else null
            }
        }.getOrNull()
    }

    /** A picture as plain pixels (blue, green, red, unused), zipped, which the PC can read without any extras. */
    private suspend fun picture(context: Context, uri: Uri): JSONObject? = withContext(Dispatchers.Default) {
        runCatching {
            val size = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            context.contentResolver.openInputStream(uri)!!.use { BitmapFactory.decodeStream(it, null, size) }
            // Every pixel of it. A really big photo goes as a file instead, because as pixels it would be huge.
            if (size.outWidth.toLong() * size.outHeight > 9_000_000 || maxOf(size.outWidth, size.outHeight) > 8000) return@withContext null
            val full = context.contentResolver.openInputStream(uri)!!.use { BitmapFactory.decodeStream(it) }!!
            val width = full.width; val height = full.height
            val flat = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
            android.graphics.Canvas(flat).run { drawColor(Color.WHITE); drawBitmap(full, 0f, 0f, null) }
            val pixels = IntArray(width * height).also { flat.getPixels(it, 0, width, 0, 0, width, height) }
            val bytes = ByteBuffer.allocate(pixels.size * 4).order(ByteOrder.LITTLE_ENDIAN).apply { asIntBuffer().put(pixels) }.array()
            val small = ByteArrayOutputStream().also { out -> DeflaterOutputStream(out, Deflater(5, true), 65536).use { it.write(bytes) } }.toByteArray()
            if (small.size > 28_000_000) return@withContext null
            JSONObject().put("image", Base64.encodeToString(small, Base64.NO_WRAP)).put("width", width).put("height", height)
        }.getOrNull()
    }
}
