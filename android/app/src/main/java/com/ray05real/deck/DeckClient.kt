package com.ray05real.deck

import android.os.Build
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject
import java.io.IOException
import java.net.HttpURLConnection
import java.net.Inet4Address
import java.net.NetworkInterface
import java.net.Proxy
import java.net.URL
import java.util.UUID

/** An open conversation with the PC, with keys made just for it. */
private class Link(val host: String, val session: String, val toPC: ByteArray, val toDevice: ByteArray)

/** The connection to the PC: the same steps as DeckClient.swift. Everything here runs on the main thread, except the network. */
class DeckClient(private val vault: Vault, private val scope: CoroutineScope) {
    enum class Status { CONNECTING, ONLINE, OFFLINE, SEARCHING }

    var pairing = vault.pairing; private set
    private var key = vault.loadKey()
    var status = Status.CONNECTING; private set(new) { if (field != new) { field = new; changed() } }
    /** The PC says this phone isn't on its list (anymore). */
    var removed = false; private set
    /** The panel, as sent by the PC. */
    var html: String? = null; private set
    var changed: () -> Unit = {}

    private var link: Link? = null
    private var count = 0L
    private var panel = ""
    private var loading = false
    private val connecting = Mutex()
    private var search: Job? = null
    private var lastSearch = 0L
    private var misses = 0
    @OptIn(ExperimentalCoroutinesApi::class) private val network = Dispatchers.IO.limitedParallelism(80)

    init { if (key == null) pairing = null }

    /** Uses a scanned code. Returns null when it worked, or what went wrong. */
    suspend fun pair(code: PairingCode): String? {
        val newKey = ByteArray(32).also(Crypto.random::nextBytes)
        val device = UUID.randomUUID().toString().uppercase()
        val name = "${Build.MANUFACTURER.replaceFirstChar { it.uppercase() }} ${Build.MODEL}".take(40)
        val about = JSONObject(mapOf("device" to device, "name" to name, "key" to newKey.base64url())).toString().toByteArray()
        val box = Crypto.sealOnce(about, Crypto.derive(code.secret, "deck pair"), "pair\n${code.code}")
        val body = JSONObject(mapOf("code" to code.code, "box" to box.base64url())).toString().toByteArray()
        val until = System.currentTimeMillis() + 20_000
        while (System.currentTimeMillis() < until) {
            for (host in code.hosts) {
                val (data, answered) = post("http://$host:${code.port}/api/pair", body, 4000) ?: continue
                if (answered == 401) return "That code has expired or was already used. Show a new one on your PC."
                val paired = runCatching {
                    val answer = JSONObject(String(data)).getString("box").fromBase64url()!!
                    JSONObject(String(Crypto.openOnce(answer, Crypto.derive(newKey, "deck paired"), "paired")))
                }.getOrNull()
                if (answered != 200 || paired?.optBoolean("ok") != true) continue
                if (!vault.saveKey(newKey)) return "This phone couldn’t store its key safely."
                key = newKey
                link = null; html = null; panel = ""; removed = false; misses = 0
                pairing = Pairing(listOf(host) + code.hosts.filter { it != host }, code.port, device, paired.getString("pc")).also { vault.pairing = it }
                status = Status.CONNECTING
                changed()
                return null
            }
            delay(1000)
        }
        return "Can’t reach your PC. Check that this phone is on the same Wi-Fi."
    }

    /** Runs while the app is on screen. Once the panel is showing, the panel itself keeps in touch with the PC. */
    suspend fun run() {
        while (true) {
            if (pairing != null && html == null) loadPanel()
            delay(1200)
        }
    }

    private suspend fun loadPanel() {
        if (loading) return
        loading = true
        try {
            val reply = JSONObject(String(request("panel", "{}".toByteArray())))
            panel = reply.getString("panel")
            html = reply.getString("html")
            changed()
        } catch (_: Exception) {
        } finally { loading = false }
    }

    /** Sends something to the PC, encrypted, and returns its decrypted answer. */
    suspend fun request(path: String, body: ByteArray): ByteArray {
        val harmless = path in setOf("ping", "config", "panel")
        for (attempt in 0..1) {
            if (!ensureLink()) break
            val link = link ?: break
            val pairing = pairing ?: break
            val number = ++count
            val sealed = withContext(Dispatchers.Default) { Crypto.seal(body, link.toPC, number, "request\n$path") }
            val answer = post("http://${link.host}:${pairing.port}/api/$path", sealed, if (path in setOf("press", "paste", "filepart", "files", "copied", "copiedpart")) 60_000 else 5000,
                mapOf("X-Deck-Session" to link.session, "X-Deck-Count" to number.toString()))
            if (answer?.second == 200) {
                val opened = runCatching { Crypto.open(answer.first, link.toDevice, number, "reply\n$path") }.getOrNull()
                if (opened != null) {
                    status = Status.ONLINE
                    if (path == "ping" && html != null && runCatching { JSONObject(String(opened)).getString("panel") }.getOrDefault(panel) != panel) {
                        scope.launch { loadPanel() }  // the panel was improved on the PC
                    }
                    return opened
                }
            }
            if (this.link?.session == link.session) this.link = null
            // 401 = the deck was restarted and forgot this conversation. It did nothing, so start a new one and retry.
            if (attempt == 0 && (answer?.second == 401 || answer == null && harmless)) continue
            break
        }
        if (status != Status.SEARCHING) status = Status.OFFLINE
        throw Offline()
    }

    private suspend fun ensureLink(): Boolean = connecting.withLock { link != null || connect() }

    private suspend fun connect(): Boolean {
        val p = pairing ?: return false
        val key = key ?: return false
        val (found, gone) = find(p.hosts + "${p.pc}.local", p, key, 3000, 4)
        if (pairing != p) return false
        if (found != null) { use(found); return true }
        misses++
        if (removed != gone) { removed = gone; changed() }
        if (search == null) status = Status.OFFLINE
        // The PC's address changes now and then. If it stays away, look for it on the whole Wi-Fi.
        if (!gone && misses >= 3 && search == null && System.currentTimeMillis() - lastSearch > 60_000) {
            lastSearch = System.currentTimeMillis()
            status = Status.SEARCHING
            search = scope.launch {
                val (there, _) = find(nearby(p.hosts.firstOrNull().orEmpty()), p, key, 1200, 64)
                if (there != null && pairing == p) use(there) else if (link == null) status = Status.OFFLINE
                search = null
            }
        }
        return false
    }

    private fun use(found: Link) {
        link = found
        count = 0
        misses = 0
        removed = false
        status = Status.ONLINE
        pairing?.let { p ->
            if (!found.host.endsWith(".local") && p.hosts.firstOrNull() != found.host) {
                pairing = p.copy(hosts = (listOf(found.host) + p.hosts.filter { it != found.host }).take(4)).also { vault.pairing = it }
            }
        }
    }

    /** Says hello to many addresses at once; the first one that proves it has our key is the PC.
        Nothing secret is sent, so it doesn't matter who else hears it. */
    private suspend fun find(hosts: List<String>, p: Pairing, key: ByteArray, timeout: Int, atOnce: Int): Pair<Link?, Boolean> {
        if (hosts.isEmpty()) return null to false
        // Of its own: waiting for an address that doesn't answer can't be interrupted, and once the PC is found there's no need to.
        val tries = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val waiting = Channel<String>(Channel.UNLIMITED).apply { hosts.forEach { trySend(it) }; close() }
        val answers = Channel<Any>(Channel.UNLIMITED)
        val workers = List(minOf(atOnce, hosts.size)) { tries.launch { for (host in waiting) answers.send(hello(host, p, key, timeout)) } }
        tries.launch { workers.joinAll(); answers.close() }
        var gone = false
        try {
            for (answer in answers) {
                if (answer is Link) return answer to false
                if (answer == true) gone = true
            }
        } finally { tries.cancel() }
        return null to gone
    }

    /** The conversation if it's our PC, true if a deck answered that doesn't know this phone, false if there's nobody. */
    private suspend fun hello(host: String, p: Pairing, key: ByteArray, timeout: Int): Any {
        val nonce = UUID.randomUUID().toString()
        val body = JSONObject(mapOf("device" to p.device, "nonce" to nonce)).toString().toByteArray()
        val (data, code) = post("http://$host:${p.port}/api/hello", body, timeout) ?: return false
        if (code == 401) return true
        return runCatching {
            val r = JSONObject(String(data))
            val session = r.getString("session"); val theirs = r.getString("nonce")
            check(r.getString("proof") == Crypto.derive(key, "deck pc proof", p.device, nonce, theirs, session, r.getString("pc")).hex())
            Link(host, session, Crypto.derive(key, "deck to pc", p.device, nonce, theirs, session), Crypto.derive(key, "deck to device", p.device, nonce, theirs, session))
        }.getOrDefault(false)
    }

    private suspend fun post(address: String, body: ByteArray, timeout: Int, headers: Map<String, String> = emptyMap()): Pair<ByteArray, Int>? = withContext(network) {
        try {
            val connection = URL(address).openConnection(Proxy.NO_PROXY) as HttpURLConnection
            connection.requestMethod = "POST"
            connection.connectTimeout = minOf(timeout, 5000)
            connection.readTimeout = timeout
            connection.doOutput = true
            connection.setFixedLengthStreamingMode(body.size)
            connection.setRequestProperty("Content-Type", "application/octet-stream")
            headers.forEach(connection::setRequestProperty)
            connection.outputStream.use { it.write(body) }
            val code = connection.responseCode
            val data = (if (code < 400) connection.inputStream else connection.errorStream)?.use { it.readBytes() } ?: ByteArray(0)
            data to code
        } catch (_: IOException) { null } catch (_: RuntimeException) { null }
    }

    /** Addresses on this Wi-Fi, nearest to the PC's last address first. Never more than a /20 (4,094 addresses). */
    private fun nearby(last: String): List<String> {
        fun number(bytes: ByteArray) = bytes.fold(0L) { n, b -> (n shl 8) or (b.toLong() and 0xff) }
        fun text(n: Long) = "${n shr 24 and 255}.${n shr 16 and 255}.${n shr 8 and 255}.${n and 255}"
        val address = runCatching {
            NetworkInterface.getNetworkInterfaces().toList().filter { it.isUp && !it.isLoopback }.sortedBy { if (it.name.startsWith("wlan")) 0 else 1 }
                .flatMap { it.interfaceAddresses }.firstOrNull { it.address is Inet4Address && it.address.isSiteLocalAddress }
        }.getOrNull() ?: return emptyList()
        val bits = maxOf(20, address.networkPrefixLength.toInt())
        val mask = 0xffffffffL shl (32 - bits) and 0xffffffffL
        val mine = number(address.address.address)
        val start = mine and mask
        val end = start or (mask xor 0xffffffffL)
        val old = last.split(".").mapNotNull { it.toLongOrNull()?.takeIf { n -> n in 0..255 } }.takeIf { it.size == 4 }?.fold(0L) { n, b -> (n shl 8) or b }
        val center = old?.takeIf { it and mask == start } ?: mine
        return (1..(end - start)).flatMap { listOf(center - it, center + it) }.filter { it > start && it < end }.map(::text)
    }
}
