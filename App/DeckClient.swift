import CryptoKit
import Darwin
import Foundation
import SwiftUI
import UIKit

// MARK: - Messages

private struct HelloReply: Decodable { let session: String; let nonce: String; let pc: String; let proof: String }
private struct BoxReply: Decodable { let box: String }
private struct PairedReply: Decodable { let ok: Bool; let pc: String }
private struct PanelReply: Decodable { let html: String; let panel: String }
private struct PingReply: Decodable { let panel: String }

/// An open conversation with the PC, with keys made just for it.
private struct Link: Sendable {
    let host: String
    let pc: String
    let session: String
    let toPC: Data
    let toDevice: Data
}

private enum HelloResult: Sendable {
    case ours(Link)
    case removed   // a deck answered, but this device isn't on its list
    case nobody
}

// MARK: - The connection

@MainActor
final class DeckClient: ObservableObject {
    enum Status { case connecting, online, offline, searching }

    @Published private(set) var pairing: Pairing?
    @Published private(set) var status: Status = .connecting
    /// The button panel, as sent by the PC.
    @Published private(set) var html: String?
    /// The PC says this device isn't on its list (anymore).
    @Published private(set) var removed = false
    @Published var scanning = false

    private var key: Data?
    private var link: Link?
    private var count: UInt64 = 0
    private var panel: String?
    private var loadingPanel = false
    private var connecting: Task<Bool, Never>?
    private var search: Task<Void, Never>?
    private var lastSearch = Date.distantPast
    private var misses = 0
    /// Stop sending files (Files.swift).
    var stopped = false

    private static let storeKey = "pairing2"

    private nonisolated static let web: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.waitsForConnectivity = false
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.connectionProxyDictionary = [:]
        c.httpCookieStorage = nil
        return URLSession(configuration: c)
    }()

    init() {
        key = KeyStore.load()
        if key != nil, let data = UserDefaults.standard.data(forKey: Self.storeKey) {
            pairing = try? JSONDecoder().decode(Pairing.self, from: data)
        }
    }

    private func save(_ new: Pairing) {
        pairing = new
        if let data = try? JSONEncoder().encode(new) { UserDefaults.standard.set(data, forKey: Self.storeKey) }
    }

    // MARK: Adding this device

    /// Uses a scanned code. Returns nil when it worked, or what went wrong.
    func pair(_ code: PairingCode) async -> String? {
        let newKey = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let device = UUID().uuidString
        let about: [String: String] = ["device": device, "name": UIDevice.current.name, "key": newKey.base64url]
        let codeKey = SymmetricKey(data: Crypto.derive(code.secret, "deck pair"))
        let answerKey = SymmetricKey(data: Crypto.derive(newKey, "deck paired"))
        guard let plain = try? JSONSerialization.data(withJSONObject: about),
              let sealed = try? AES.GCM.seal(plain, using: codeKey, authenticating: Data("pair\n\(code.code)".utf8)),
              let box = sealed.combined,
              let body = try? JSONSerialization.data(withJSONObject: ["code": code.code, "box": box.base64url])
        else { return "Something went wrong. Try again." }

        // The first try also makes iPadOS ask about the local network, so keep trying while that's being answered.
        let until = Date().addingTimeInterval(40)
        while Date() < until, !Task.isCancelled {
            for host in code.hosts {
                guard let (data, answered) = await Self.post("http://\(host):\(code.port)/api/pair", body, timeout: 4)
                else { continue }
                if answered == 401 { return "That code has expired or was already used. Show a new one on your PC." }
                guard answered == 200,
                      let reply = try? JSONDecoder().decode(BoxReply.self, from: data),
                      let answer = Data(base64url: reply.box),
                      let answerBox = try? AES.GCM.SealedBox(combined: answer),
                      let opened = try? AES.GCM.open(answerBox, using: answerKey, authenticating: Data("paired".utf8)),
                      let paired = try? JSONDecoder().decode(PairedReply.self, from: opened), paired.ok
                else { continue }
                guard KeyStore.save(newKey) else { return "This device couldn’t store its key safely." }
                key = newKey
                link = nil
                html = nil
                panel = nil
                removed = false
                misses = 0
                status = .connecting
                save(Pairing(hosts: [host] + code.hosts.filter { $0 != host }, port: code.port, device: device, pc: paired.pc))
                scanning = false
                return nil
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return "Can’t reach your PC. Check that this device is on the same Wi-Fi, and that Deck is allowed in "
            + "Settings › Privacy & Security › Local Network."
    }

    private nonisolated static func post(_ address: String, _ body: Data, timeout: TimeInterval,
                                         headers: [String: String] = [:]) async -> (Data, Int)? {
        guard let url = URL(string: address) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        guard let (data, response) = try? await web.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        return (data, http.statusCode)
    }

    // MARK: Staying connected

    /// Runs while the app is on screen. Once the panel is showing, the panel itself keeps in touch with the PC.
    func run() async {
        while !Task.isCancelled {
            if pairing != nil, html == nil { await loadPanel() }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
        }
    }

    private func loadPanel() async {
        guard !loadingPanel else { return }
        loadingPanel = true
        defer { loadingPanel = false }
        if let data = try? await request("panel", Data("{}".utf8)),
           let reply = try? JSONDecoder().decode(PanelReply.self, from: data) {
            panel = reply.panel
            html = reply.html
        }
    }

    /// Sends something to the PC, encrypted, and returns its decrypted answer.
    func request(_ path: String, _ body: Data) async throws -> Data {
        for attempt in 0..<2 {
            guard await ensureLink(), let link, let pairing else { throw DeckError.offline }
            count += 1
            let number = count
            let sealed = try Crypto.seal(body, key: link.toPC, count: number, about: "request\n\(path)")
            let answer = await Self.post("http://\(link.host):\(pairing.port)/api/\(path)", sealed,
                                         timeout: ["press", "paste", "filepart", "files", "copied", "copiedpart"].contains(path) ? 60 : 5,
                                         headers: ["X-Deck-Session": link.session, "X-Deck-Count": String(number)])
            if let (data, code) = answer, code == 200,
               let opened = try? Crypto.open(data, key: link.toDevice, count: number, about: "reply\n\(path)") {
                status = .online
                if path == "ping", let ping = try? JSONDecoder().decode(PingReply.self, from: opened), ping.panel != panel {
                    Task { await loadPanel() }  // the panel was improved on the PC
                }
                return opened
            }
            if self.link?.session == link.session { self.link = nil }
            // 401 = the deck was restarted and forgot this conversation. It did nothing, so start a new one and retry.
            if attempt == 0, answer?.1 == 401 { continue }
            break
        }
        if !Task.isCancelled { status = .offline }
        throw DeckError.offline
    }

    private func ensureLink() async -> Bool {
        if link != nil { return true }
        if let connecting { return await connecting.value }
        let task = Task { await connect() }
        connecting = task
        let ok = await task.value
        connecting = nil
        return ok
    }

    private func connect() async -> Bool {
        guard let p = pairing, let key else { return false }
        let (found, gone) = await Self.find(p.hosts + ["\(p.pc).local"], p, key, timeout: 3, atOnce: 4)
        guard pairing == p else { return false }
        if let found {
            use(found)
            return true
        }
        misses += 1
        removed = gone
        if search == nil { status = .offline }
        // The PC's address changes now and then. If it stays away, look for it on the whole Wi-Fi.
        if !gone, misses >= 3, search == nil, Date().timeIntervalSince(lastSearch) > 60 {
            lastSearch = Date()
            status = .searching
            search = Task {
                let (found, _) = await Self.find(Network.nearby(around: p.hosts.first ?? ""), p, key, timeout: 1.2, atOnce: 64)
                if let found, self.pairing == p {
                    self.use(found)
                } else if self.link == nil {
                    self.status = .offline
                }
                self.search = nil
            }
        }
        return false
    }

    private func use(_ found: Link) {
        link = found
        count = 0
        misses = 0
        removed = false
        status = .online
        if var p = pairing, !found.host.hasSuffix(".local"), p.hosts.first != found.host {
            p.hosts = [found.host] + Array(p.hosts.filter { $0 != found.host }.prefix(3))
            save(p)
        }
    }

    /// Says hello to many addresses at once; the first one that proves it has our key is the PC.
    /// Nothing secret is sent, so it doesn't matter who else hears it.
    private nonisolated static func find(_ hosts: [String], _ p: Pairing, _ key: Data, timeout: TimeInterval,
                                         atOnce: Int) async -> (Link?, Bool) {
        await withTaskGroup(of: HelloResult.self, returning: (Link?, Bool).self) { group in
            var waiting = hosts.makeIterator()
            var removed = false
            for _ in 0..<atOnce {
                guard let host = waiting.next() else { break }
                group.addTask { await hello(host, p, key, timeout: timeout) }
            }
            while let result = await group.next() {
                switch result {
                case .ours(let link):
                    group.cancelAll()
                    return (link, false)
                case .removed:
                    removed = true
                case .nobody:
                    break
                }
                if let host = waiting.next() {
                    group.addTask { await hello(host, p, key, timeout: timeout) }
                }
            }
            return (nil, removed)
        }
    }

    private nonisolated static func hello(_ host: String, _ p: Pairing, _ key: Data,
                                          timeout: TimeInterval) async -> HelloResult {
        let nonce = UUID().uuidString
        guard let body = try? JSONSerialization.data(withJSONObject: ["device": p.device, "nonce": nonce]),
              let (data, code) = await post("http://\(host):\(p.port)/api/hello", body, timeout: timeout)
        else { return .nobody }
        if code == 401 { return .removed }
        guard code == 200, let r = try? JSONDecoder().decode(HelloReply.self, from: data),
              r.proof == Crypto.derive(key, "deck pc proof", p.device, nonce, r.nonce, r.session, r.pc).hex
        else { return .nobody }
        return .ours(Link(host: host, pc: r.pc, session: r.session,
                          toPC: Crypto.derive(key, "deck to pc", p.device, nonce, r.nonce, r.session),
                          toDevice: Crypto.derive(key, "deck to device", p.device, nonce, r.nonce, r.session)))
    }
}

// MARK: - The Wi-Fi network

enum Network {
    /// Addresses on this Wi-Fi, nearest to the PC's last address first. Never more than a /20 (4,094 addresses).
    static func nearby(around last: String) -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard String(cString: item.pointee.ifa_name) == "en0",
                  let address = item.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  let netmask = item.pointee.ifa_netmask else { continue }
            let mine = ipv4(address)
            let mask = max(ipv4(netmask), 0xFFFF_F000)
            let start = mine & mask
            let end = start | ~mask
            guard end - start > 2 else { return [] }
            var center = mine
            if let pc = number(last), pc & mask == start { center = pc }
            var result: [String] = []
            for step in 1...(end - start) {
                if center - start > step { result.append(text(center - step)) }
                if end - center > step { result.append(text(center + step)) }
            }
            return result
        }
        return []
    }

    private static func ipv4(_ address: UnsafeMutablePointer<sockaddr>) -> UInt32 {
        address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
    }

    private static func number(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return nil }
        return parts.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    private static func text(_ n: UInt32) -> String {
        "\((n >> 24) & 0xff).\((n >> 16) & 0xff).\((n >> 8) & 0xff).\(n & 0xff)"
    }
}
