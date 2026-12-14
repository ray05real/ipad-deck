import CryptoKit
import Foundation
import Security

enum DeckError: Error { case offline }

/// What the QR code on the PC holds. It works once, for a few minutes.
struct PairingCode {
    let hosts: [String]
    let port: Int
    let code: String
    let secret: Data
    let pc: String

    init?(link: String) {
        guard let parts = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "ipaddeck", parts.host == "pair" else { return nil }
        var values: [String: String] = [:]
        for item in parts.queryItems ?? [] { values[item.name] = item.value ?? "" }
        let hosts = (values["h"] ?? "").split(separator: ",").map(String.init)
        guard !hosts.isEmpty, let code = values["c"], !code.isEmpty,
              let secret = Data(base64url: values["s"] ?? ""), secret.count == 32 else { return nil }
        self.hosts = hosts
        self.port = Int(values["p"] ?? "") ?? 8765
        self.code = code
        self.secret = secret
        self.pc = values["n"] ?? "your PC"
    }
}

/// The PC this device was added to. The secret key is kept apart, in the Keychain.
struct Pairing: Codable, Equatable, Sendable {
    var hosts: [String]
    var port: Int
    var device: String
    var pc: String
}

/// This device's secret key: made here, never leaves this device, not in backups, only readable while it's unlocked.
enum KeyStore {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "ipaddeck.device-key",
         kSecAttrAccount as String: "pc"]
    }

    private static var file: URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("device.key")
    }

    static func save(_ key: Data) -> Bool {
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = key
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        if SecItemAdd(item as CFDictionary, nil) == errSecSuccess {
            if let file { try? FileManager.default.removeItem(at: file) }
            return true
        }
        // Some sideloading certificates don't allow the Keychain: then an encrypted file only this app can read.
        guard var file else { return false }
        do {
            try key.write(to: file, options: [.atomic, .completeFileProtection])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try file.setResourceValues(values)
            return true
        } catch {
            return false
        }
    }

    static func load() -> Data? {
        var ask = query
        ask[kSecReturnData as String] = true
        var found: CFTypeRef?
        if SecItemCopyMatching(ask as CFDictionary, &found) == errSecSuccess, let data = found as? Data { return data }
        return file.flatMap { try? Data(contentsOf: $0) }
    }
}

/// Apple's own encryption, following the same steps as secure.py on the PC.
enum Crypto {
    static func derive(_ key: Data, _ parts: String...) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(parts.joined(separator: "\n").utf8), using: SymmetricKey(data: key)))
    }

    /// Every message has its own number, so its nonce is never used twice.
    private static func nonce(_ count: UInt64) throws -> AES.GCM.Nonce {
        var bytes = [UInt8](repeating: 0, count: 4)
        withUnsafeBytes(of: count.bigEndian) { bytes.append(contentsOf: $0) }
        return try AES.GCM.Nonce(data: bytes)
    }

    static func seal(_ data: Data, key: Data, count: UInt64, about: String) throws -> Data {
        let box = try AES.GCM.seal(data, using: SymmetricKey(data: key), nonce: nonce(count), authenticating: Data(about.utf8))
        return box.ciphertext + box.tag
    }

    static func open(_ data: Data, key: Data, count: UInt64, about: String) throws -> Data {
        guard data.count >= 16 else { throw DeckError.offline }
        let box = try AES.GCM.SealedBox(nonce: nonce(count), ciphertext: data.dropLast(16), tag: data.suffix(16))
        return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: Data(about.utf8))
    }
}

extension Data {
    init?(base64url text: String) {
        var t = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        self.init(base64Encoded: t)
    }

    var base64url: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
