import ImageIO
import PhotosUI
import UIKit
import UniformTypeIdentifiers

/// A file on its way to the PC: Deck's own copy of it, deleted afterwards. It's exactly what it was on this device, with
/// one exception: photos in Apple's HEIC format become JPEG, in full size and the best quality, because many Windows
/// programs and websites can't open HEIC.
struct Outgoing: Sendable {
    let url: URL
    let name: String

    private static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sending", isDirectory: true)

    static func tidy() { try? FileManager.default.removeItem(at: folder) }

    /// Whether this is something to send as a file. Text, links and single pictures are pasted as what they are.
    static func isFile(_ provider: NSItemProvider) -> Bool {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        if types.contains(.fileURL) { return true }
        if provider.canLoadObject(ofClass: UIImage.self) { return false }
        if types.contains(where: { $0.conforms(to: .audiovisualContent) || $0.conforms(to: .pdf) }) { return true }
        if provider.canLoadObject(ofClass: NSString.self) || provider.canLoadObject(ofClass: NSURL.self) { return false }
        return types.contains { $0.conforms(to: .data) || $0.conforms(to: .package) }
    }

    static func load(_ providers: [NSItemProvider]) async -> [Outgoing] {
        var files: [Outgoing] = []
        for provider in providers { if let file = await load(provider) { files.append(file) } }
        return files
    }

    private static func load(_ provider: NSItemProvider) async -> Outgoing? {
        // The first type is the one closest to the original.
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }.filter { !$0.conforms(to: .url) && !$0.conforms(to: .livePhoto) }
        let type = types.first { $0.conforms(to: .audiovisualContent) || $0.conforms(to: .image) }
            ?? types.first { $0.conforms(to: .data) || $0.conforms(to: .package) } ?? .item
        return await withCheckedContinuation { waiting in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                // iOS deletes its copy as soon as this is done.
                waiting.resume(returning: url.flatMap { take($0, named: provider.suggestedName, type: type) })
            }
        }
    }

    static func take(_ source: URL, named suggested: String? = nil, type: UTType? = nil) -> Outgoing? {
        let files = FileManager.default
        let own = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard (try? files.createDirectory(at: own, withIntermediateDirectories: true)) != nil else { return nil }
        let target = own.appendingPathComponent("file")
        let ending = source.pathExtension.isEmpty ? type?.preferredFilenameExtension ?? "" : source.pathExtension
        var name = suggested.flatMap { $0.isEmpty ? nil : $0 } ?? source.lastPathComponent
        if !ending.isEmpty, !name.lowercased().hasSuffix("." + ending.lowercased()) { name += "." + ending }

        var isFolder: ObjCBool = false
        _ = files.fileExists(atPath: source.path, isDirectory: &isFolder)
        if isFolder.boolValue {  // like some Pages documents: iOS makes one .zip of it
            var copied = false
            NSFileCoordinator().coordinate(readingItemAt: source, options: .forUploading, error: nil) { zip in
                copied = (try? files.copyItem(at: zip, to: target)) != nil
            }
            return copied ? Outgoing(url: target, name: name + ".zip") : nil
        }
        guard (try? files.copyItem(at: source, to: target)) != nil else { return nil }
        return fromHEIC(target, name) ?? Outgoing(url: target, name: name)
    }

    static func jpeg(_ image: UIImage) -> Outgoing? {
        let own = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        let target = own.appendingPathComponent("file")
        guard let data = image.jpegData(compressionQuality: 1), (try? data.write(to: target)) != nil else { return nil }
        return Outgoing(url: target, name: "Picture.jpg")
    }

    private static func fromHEIC(_ file: URL, _ name: String) -> Outgoing? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil), let type = CGImageSourceGetType(source) as String?,
              type.hasPrefix("public.hei") else { return nil }
        let target = file.deletingLastPathComponent().appendingPathComponent("jpeg")
        guard let out = CGImageDestinationCreateWithURL(target as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImageFromSource(out, source, CGImageSourceGetPrimaryImageIndex(source),
                                             [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
        guard CGImageDestinationFinalize(out) else { return nil }
        return Outgoing(url: target, name: (name as NSString).deletingPathExtension + ".jpg")
    }
}

/// Choosing photos, videos or files, with iOS's own screens for it. Deck only gets what's chosen there, so this needs no
/// permission.
@MainActor
final class FilePicker: NSObject, PHPickerViewControllerDelegate, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    private var chosen: (([NSItemProvider], [URL]) -> Void)?

    static func ask(_ what: String, over view: UIView, loading: () -> Void) async -> [Outgoing] {
        let picker = FilePicker()
        let (providers, urls) = await withCheckedContinuation { (waiting: CheckedContinuation<([NSItemProvider], [URL]), Never>) in
            picker.chosen = { waiting.resume(returning: ($0, $1)) }
            picker.show(what, over: view)
        }
        withExtendedLifetime(picker) {}  // iOS's screens don't hold on to it themselves
        guard !providers.isEmpty || !urls.isEmpty else { return [] }
        loading()  // a video may have to come from iCloud first
        let files = await Task.detached { urls.compactMap { Outgoing.take($0) } }.value
        return await Outgoing.load(providers) + files
    }

    private func show(_ what: String, over view: UIView) {
        guard var top = view.window?.rootViewController else { return done([], []) }
        while let next = top.presentedViewController { top = next }
        let screen: UIViewController
        if what == "photos" {
            var wanted = PHPickerConfiguration()
            wanted.filter = .any(of: [.images, .videos])
            wanted.selectionLimit = 20
            wanted.selection = .ordered
            wanted.preferredAssetRepresentationMode = .current  // the original: iOS would make a smaller copy otherwise
            let picker = PHPickerViewController(configuration: wanted)
            picker.delegate = self
            screen = picker
        } else {
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
            picker.allowsMultipleSelection = true
            picker.delegate = self
            screen = picker
        }
        screen.presentationController?.delegate = self
        top.present(screen, animated: true)
    }

    private func done(_ providers: [NSItemProvider], _ urls: [URL]) {
        chosen?(providers, urls)
        chosen = nil
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        done(results.map(\.itemProvider), [])
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { done([], urls) }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { done([], []) }
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { done([], []) }
}

/// A little more time to finish if you leave Deck while it's sending.
@MainActor
private final class MoreTime {
    private var task = UIBackgroundTaskIdentifier.invalid

    init() {
        task = UIApplication.shared.beginBackgroundTask { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}

extension DeckClient {
    /// Sends files to the PC in pieces, and has them pasted there. Returns what to tell the panel.
    func send(_ files: [Outgoing], tell: @escaping ([String: Any]?) -> Void) async -> [String: Any] {
        stopped = false
        let more = MoreTime()
        defer {
            more.end()
            tell(nil)
        }
        let sizes = files.map { (try? $0.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
        let total = max(1, sizes.reduce(0, +))
        var sent = 0, ids: [String] = []

        func giveUp(_ problem: String?) async -> [String: Any] {
            if !ids.isEmpty { _ = await ask("filestop", json(["ids": ids]), tries: 1) }
            if stopped { return ["ok": false, "cancelled": true] }
            let words = problem == "Unknown request" ? "Deck on your PC is too old for this. Install the new version there first." : problem
            return ["ok": false, "error": words ?? "The connection to your PC was lost."]
        }

        _ = try? await request("ping", json([:]))  // the PC only takes big messages in a conversation that's going
        for (i, file) in files.enumerated() {
            let what = "Sending " + (files.count > 1 ? "\(i + 1) of \(files.count): " : "") + file.name
            tell(["text": what, "part": Double(sent) / Double(total)])
            guard let start = await ask("filestart", json(["name": file.name, "size": sizes[i]])) else { return await giveUp(nil) }
            guard start["ok"] as? Bool == true, let id = start["id"] as? String, let number = Data(hex: id) else {
                return await giveUp(start["error"] as? String)
            }
            ids.append(id)
            guard let handle = try? FileHandle(forReadingFrom: file.url) else { return await giveUp("\(file.name) couldn’t be read.") }
            defer { try? handle.close() }
            var at = 0
            while at < sizes[i] {
                if stopped { return await giveUp(nil) }
                guard let data = try? handle.read(upToCount: min(4 << 20, start["piece"] as? Int ?? 1 << 20)), !data.isEmpty else {
                    return await giveUp("\(file.name) couldn’t be read.")
                }
                var piece = number
                withUnsafeBytes(of: UInt64(at).bigEndian) { piece.append(contentsOf: $0) }
                piece.append(data)
                guard let answer = await ask("filepart", piece) else { return await giveUp(nil) }
                guard answer["ok"] as? Bool == true else { return await giveUp(answer["error"] as? String) }
                at += data.count
                sent += data.count
                tell(["text": what, "part": Double(sent) / Double(total)])
            }
        }
        if stopped { return await giveUp(nil) }
        guard let answer = await ask("files", json(["ids": ids]), tries: 1) else {
            return ["ok": false, "error": "The connection was lost just before the end. Look in Downloads › Deck on your PC."]
        }
        return answer
    }

    private func json(_ object: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8) }

    /// Asks the PC, and tries again if the Wi-Fi drops for a moment. (A piece that arrives twice does no harm.)
    private func ask(_ path: String, _ body: Data, tries: Int = 6) async -> [String: Any]? {
        for attempt in 1...tries {
            if let data = try? await request(path, body),
               let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return answer }
            if stopped || attempt == tries { return nil }
            try? await Task.sleep(nanoseconds: 600_000_000 * UInt64(attempt))
            _ = try? await request("ping", json([:]))
        }
        return nil
    }
}

extension Data {
    init?(hex text: String) {
        let digits = Array(text.utf8)
        guard digits.count % 2 == 0 else { return nil }
        self.init()
        for i in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(decoding: digits[i...i + 1], as: UTF8.self), radix: 16) else { return nil }
            append(byte)
        }
    }
}
