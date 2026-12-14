package com.ray05real.deck

import android.content.Context
import android.net.Uri
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.nio.ByteBuffer
import java.security.KeyStore
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

class Offline : Exception("offline")

/** Android's own encryption, following the same steps as secure.py on the PC and the iPhone app. */
object Crypto {
    val random = SecureRandom()

    fun derive(key: ByteArray, vararg parts: String): ByteArray =
        Mac.getInstance("HmacSHA256").run { init(SecretKeySpec(key, "HmacSHA256")); doFinal(parts.joinToString("\n").toByteArray()) }

    private fun cipher(mode: Int, key: ByteArray, nonce: ByteArray, about: String) =
        Cipher.getInstance("AES/GCM/NoPadding").apply { init(mode, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce)); updateAAD(about.toByteArray()) }

    /** Every message has its own number, so its nonce is never used twice. */
    private fun nonce(count: Long) = ByteBuffer.allocate(12).putInt(0).putLong(count).array()

    fun seal(data: ByteArray, key: ByteArray, count: Long, about: String): ByteArray = cipher(Cipher.ENCRYPT_MODE, key, nonce(count), about).doFinal(data)
    fun open(data: ByteArray, key: ByteArray, count: Long, about: String): ByteArray = cipher(Cipher.DECRYPT_MODE, key, nonce(count), about).doFinal(data)

    /** With a random nonce in front, for adding this device. */
    fun sealOnce(data: ByteArray, key: ByteArray, about: String): ByteArray {
        val nonce = ByteArray(12).also(random::nextBytes)
        return nonce + cipher(Cipher.ENCRYPT_MODE, key, nonce, about).doFinal(data)
    }
    fun openOnce(box: ByteArray, key: ByteArray, about: String): ByteArray =
        cipher(Cipher.DECRYPT_MODE, key, box.copyOf(12), about).doFinal(box, 12, box.size - 12)
}

fun ByteArray.base64url(): String = Base64.encodeToString(this, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
fun String.fromBase64url(): ByteArray? = runCatching { Base64.decode(this, Base64.URL_SAFE) }.getOrNull()
fun ByteArray.hex(): String = joinToString("") { "%02x".format(it) }

/** What the QR code on the PC holds. It works once, for a few minutes. */
class PairingCode(val hosts: List<String>, val port: Int, val code: String, val secret: ByteArray, val pc: String) {
    companion object {
        fun from(link: String): PairingCode? {
            val uri = runCatching { Uri.parse(link.trim()) }.getOrNull() ?: return null
            if (!uri.scheme.equals("ipaddeck", true) || uri.host != "pair") return null
            val hosts = uri.getQueryParameter("h").orEmpty().split(",").filter { it.isNotBlank() }
            val code = uri.getQueryParameter("c").orEmpty()
            val secret = uri.getQueryParameter("s").orEmpty().fromBase64url()
            if (hosts.isEmpty() || code.isEmpty() || secret?.size != 32) return null
            return PairingCode(hosts, uri.getQueryParameter("p")?.toIntOrNull() ?: 8765, code, secret, uri.getQueryParameter("n") ?: "your PC")
        }
    }
}

/** The PC this phone was added to, and this phone's secret key: made here, never leaves it, and locked with a key that only
    the phone's own security chip can use. */
class Vault(context: Context) {
    private val store = context.getSharedPreferences("deck", Context.MODE_PRIVATE)

    private fun lock(): SecretKey {
        val keys = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (keys.getKey("deck", null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder("deck", KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).setKeySize(256).build())
            generateKey()
        }
    }

    fun saveKey(key: ByteArray): Boolean = runCatching {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.ENCRYPT_MODE, lock()) }
        store.edit().putString("key", (cipher.iv + cipher.doFinal(key)).base64url()).commit()
    }.getOrDefault(false)

    fun loadKey(): ByteArray? = runCatching {
        val box = store.getString("key", null)!!.fromBase64url()!!
        Cipher.getInstance("AES/GCM/NoPadding").run { init(Cipher.DECRYPT_MODE, lock(), GCMParameterSpec(128, box, 0, 12)); doFinal(box, 12, box.size - 12) }
    }.getOrNull()

    var pairing: Pairing?
        get() = store.getString("device", null)?.let { Pairing(store.getString("hosts", "")!!.split(","), store.getInt("port", 8765), it, store.getString("pc", "")!!) }
        set(new) = store.edit().run { new?.let { putString("hosts", it.hosts.joinToString(",")); putInt("port", it.port); putString("device", it.device); putString("pc", it.pc) } ?: clear(); apply() }

    var turn: String
        get() = store.getString("turn", "auto")!!
        set(way) = store.edit().putString("turn", way).apply()
    var sentScreenshot: Long
        get() = store.getLong("screenshot", -1)
        set(id) = store.edit().putLong("screenshot", id).apply()
}

data class Pairing(val hosts: List<String>, val port: Int, val device: String, val pc: String)
