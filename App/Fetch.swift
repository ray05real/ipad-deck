import Photos
import UIKit
import UniformTypeIdentifiers

/// The other way: what's copied on the PC comes to this device's clipboard. Files can be saved, too: photos and videos in
/// your photos, everything else in a folder you choose once. That folder isn't Deck's, so nothing in it is lost if Deck is
/// deleted.
@MainActor
final class Fetched {
    static let shared = Fetched()

    private(set) var files: [URL] = []
    private static let place = FileManager.default.temporaryDirectory.appendingPathComponent("from the PC", isDirectory: true)
    private static let folderKey = "folderForFiles"
    /// More than this would take too much memory on the clipboard.
    private static let mostForClipboard = 150_000_000

    private func words(_ problem: String) -> [String: Any] { ["ok": false, "error": problem] }

    // MARK: Getting it

    func get(from deck: DeckClient, tell: @escaping ([String: Any]?) -> Void) async -> [String: Any] {
        deck.stopped = false
        defer { tell(nil) }
        files = []
        try? FileManager.default.removeItem(at: Self.place)
        tell(["text": "Asking your PC…", "part": 0])
        guard let offer = await ask(deck, "copied", [:]) else { return words("Can’t reach your PC.") }
        guard offer["ok"] as? Bool == true else {
            let problem = offer["error"] as? String
            return words(problem == "Unknown request" ? "Deck on your PC is too old for this. Install the new version there first." : problem ?? "That didn’t work.")
        }
        if let text = offer["text"] as? String {
            if let link = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), ["http", "https"].contains(link.scheme?.lowercased()), link.host != nil {
                UIPasteboard.general.items = [[UTType.url.identifier: link, UTType.utf8PlainText.identifier: text]]
            } else {
                UIPasteboard.general.string = text
            }
            Screenshot.look()
            return ["ok": true, "text": ""]
        }

        let offered = (offer["files"] as? [[String: Any]] ?? []).compactMap { one -> (id: String, name: String, size: Int)? in
            guard let id = one["id"] as? String, let name = one["name"] as? String, let size = one["size"] as? Int, size >= 0 else { return nil }
            return (id, Self.safe(name), size)
        }
        let total = offered.reduce(0) { $0 + $1.size }
        let free = (try? Self.place.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? .max
        guard !offered.isEmpty else { return words("That didn’t work.") }
        guard Int64(total) * 2 + 200_000_000 < free else { return words("There isn’t enough free space on this \(Clipboard.device) for that.") }
        var got: [URL] = [], done = 0
        let problem = await download(offered, total: max(1, total), from: deck, into: &got, done: &done, tell: tell)
        _ = await ask(deck, "copieddone", ["ids": offered.map(\.id)], tries: 1)
        if deck.stopped || problem != nil {
            try? FileManager.default.removeItem(at: Self.place)
            return deck.stopped ? ["ok": false, "cancelled": true] : words(problem ?? "")
        }
        files = got
        let fits = total <= Self.mostForClipboard
        if fits { Self.copy(got) }
        return ["ok": true, "files": got.map(\.lastPathComponent), "clipboard": fits]
    }

    /// Returns what went wrong, or nil.
    private func download(_ offered: [(id: String, name: String, size: Int)], total: Int, from deck: DeckClient, into got: inout [URL],
                          done: inout Int, tell: ([String: Any]?) -> Void) async -> String? {
        let more = MoreTime()
        defer { more.end() }
        for (i, file) in offered.enumerated() {
            // Each in a folder of its own, so two files can have the same name.
            let folder = Self.place.appendingPathComponent(String(i), isDirectory: true), target = folder.appendingPathComponent(file.name)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: target.path, contents: nil), let handle = try? FileHandle(forWritingTo: target) else {
                return "\(file.name) couldn’t be saved."
            }
            defer { try? handle.close() }
            let what = "Getting " + (offered.count > 1 ? "\(i + 1) of \(offered.count): " : "") + file.name
            var at = 0
            tell(["text": what, "part": Double(done) / Double(total)])
            while at < file.size {
                if deck.stopped { return nil }
                guard let answer = await piece(deck, file.id, at) else { return deck.stopped ? nil : "The connection to your PC was lost." }
                guard answer.first == 1 else {
                    let said = try? JSONSerialization.jsonObject(with: answer.dropFirst()) as? [String: Any]
                    return said?["error"] as? String ?? "That didn’t work."
                }
                let data = answer.dropFirst()
                guard !data.isEmpty, at + data.count <= file.size, (try? handle.write(contentsOf: data)) != nil else { return "\(file.name) couldn’t be saved." }
                at += data.count
                done += data.count
                tell(["text": what, "part": Double(done) / Double(total)])
            }
            got.append(target)
        }
        return nil
    }

    private func piece(_ deck: DeckClient, _ id: String, _ at: Int) async -> Data? {
        let body = (try? JSONSerialization.data(withJSONObject: ["id": id, "at": at] as [String: Any])) ?? Data()
        for attempt in 1...6 {
            if let data = try? await deck.request("copiedpart", body) { return data }
            if deck.stopped || attempt == 6 { return nil }
            try? await Task.sleep(nanoseconds: 600_000_000 * UInt64(attempt))
        }
        return nil
    }

    private func ask(_ deck: DeckClient, _ path: String, _ body: [String: Any], tries: Int = 2) async -> [String: Any]? {
        for _ in 0..<tries {
            if let data = try? await deck.request(path, (try? JSONSerialization.data(withJSONObject: body)) ?? Data()),
               let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return answer }
        }
        return nil
    }

    private static func safe(_ name: String) -> String {
        let clean = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty || clean.hasPrefix(".") ? "File" + clean : String(clean.suffix(200))
    }

    private static func copy(_ files: [URL]) {
        UIPasteboard.general.setItems(files.compactMap { file in
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
            return [(UTType(filenameExtension: file.pathExtension) ?? .data).identifier: data]
        })
        Screenshot.look()
    }

    // MARK: Keeping it

    /// Photos and videos go to your photos, everything else to your folder.
    func save(over view: UIView?) async -> [String: Any] {
        guard !files.isEmpty else { return words("That isn’t here anymore. Press the button again.") }
        var toFolder: [URL] = [], inPhotos = 0, refused = false
        for file in files {
            let type = UTType(filenameExtension: file.pathExtension) ?? .data
            guard type.conforms(to: .image) || type.conforms(to: .movie) else { toFolder.append(file); continue }
            switch await Self.addToPhotos(file, video: type.conforms(to: .movie)) {
            case .done: inPhotos += 1
            case .refused: refused = true; toFolder.append(file)
            case .unknown: toFolder.append(file)  // a kind that Photos can't open
            }
        }
        var said: [String] = []
        if inPhotos > 0 { said.append(inPhotos == 1 ? "Saved to your photos." : "\(inPhotos) saved to your photos.") }
        if !toFolder.isEmpty {
            guard let folder = await Self.folder(over: view) else { return ["ok": inPhotos > 0, "cancelled": inPhotos == 0, "said": said.joined(separator: " ")] }
            let wasPicture = toFolder.contains { (UTType(filenameExtension: $0.pathExtension) ?? .data).conforms(to: .audiovisualContent) || (UTType(filenameExtension: $0.pathExtension) ?? .data).conforms(to: .image) }
            guard let names = Self.put(toFolder, in: folder) else { return words("That couldn’t be saved in “\(folder.lastPathComponent)”. Choose another folder with ⋯ on the deck.") }
            said.append((names.count == 1 ? "“\(names[0])” is" : "\(names.count) files are") + " in Files, in “\(folder.lastPathComponent)”."
                + (refused ? " (Deck may not add to your photos: you can change that in Settings.)" : wasPicture ? " (Photos can’t open that kind.)" : ""))
        }
        return ["ok": true, "said": said.joined(separator: " ")]
    }

    private enum Added { case done, refused, unknown }

    private static func addToPhotos(_ file: URL, video: Bool) async -> Added {
        var access = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if access == .notDetermined { access = await PHPhotoLibrary.requestAuthorization(for: .addOnly) }
        guard access == .authorized || access == .limited else { return .refused }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = file.lastPathComponent
                PHAssetCreationRequest.forAsset().addResource(with: video ? .video : .photo, fileURL: file, options: options)  // the file as it is
            }
            return .done
        } catch {
            return .unknown
        }
    }

    /// The folder for files. iOS lets Deck keep using the one you chose.
    private static func folder(over view: UIView?) async -> URL? {
        if let known = UserDefaults.standard.data(forKey: folderKey) {
            var old = false
            if let url = try? URL(resolvingBookmarkData: known, bookmarkDataIsStale: &old) {
                let open = url.startAccessingSecurityScopedResource()
                defer { if open { url.stopAccessingSecurityScopedResource() } }
                if (try? url.checkResourceIsReachable()) == true {
                    if old { remember(url) }
                    return url
                }
            }
        }
        return await choose(over: view)
    }

    private static func remember(_ url: URL) {
        if let mark = try? url.bookmarkData(options: .minimalBookmark) { UserDefaults.standard.set(mark, forKey: folderKey) }
    }

    @discardableResult
    static func choose(over view: UIView?) async -> URL? {
        guard let view, let url = await FolderPicker.ask(over: view) else { return nil }
        let open = url.startAccessingSecurityScopedResource()
        defer { if open { url.stopAccessingSecurityScopedResource() } }
        remember(url)
        return url
    }

    /// Returns their names there, or nil if it didn't work. Never replaces a file.
    private static func put(_ files: [URL], in folder: URL) -> [String]? {
        let open = folder.startAccessingSecurityScopedResource()
        defer { if open { folder.stopAccessingSecurityScopedResource() } }
        var names: [String] = []
        for file in files {
            let stem = file.deletingPathExtension().lastPathComponent, ending = file.pathExtension.isEmpty ? "" : "." + file.pathExtension
            var target = folder.appendingPathComponent(file.lastPathComponent), number = 2, worked = false
            while FileManager.default.fileExists(atPath: target.path) { target = folder.appendingPathComponent("\(stem) \(number)\(ending)"); number += 1 }
            NSFileCoordinator().coordinate(writingItemAt: target, options: [], error: nil) { place in
                worked = (try? FileManager.default.copyItem(at: file, to: place)) != nil
            }
            guard worked else { return nil }
            names.append(target.lastPathComponent)
        }
        return names
    }

    func share(over view: UIView?) -> [String: Any] {
        guard !files.isEmpty else { return words("That isn’t here anymore. Press the button again.") }
        guard let view, var top = view.window?.rootViewController else { return words("That didn’t work.") }
        while let next = top.presentedViewController { top = next }
        let sheet = UIActivityViewController(activityItems: files, applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: 60, width: 1, height: 1)
        top.present(sheet, animated: true)
        return ["ok": true, "cancelled": true]  // the bar stays, in case you want to save it as well
    }

    #if DEBUG
    /// For ios_send.py: use this folder instead of asking.
    static func pretendFolder() -> URL {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("My folder", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        remember(url)
        return url
    }
    #endif
}

/// iOS's own screen for choosing a folder.
@MainActor
private final class FolderPicker: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    private var chosen: ((URL?) -> Void)?

    static func ask(over view: UIView) async -> URL? {
        guard var top = view.window?.rootViewController else { return nil }
        while let next = top.presentedViewController { top = next }
        // Say what it's for first: iOS's screen itself doesn't.
        let go = await withCheckedContinuation { (waiting: CheckedContinuation<Bool, Never>) in
            let words = UIAlertController(title: "Where should files from your PC go?", message: "Choose or make a folder, for example in iCloud Drive. Deck will use it from now on, and everything in it stays if you ever delete Deck.", preferredStyle: .alert)
            words.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in waiting.resume(returning: false) })
            words.addAction(UIAlertAction(title: "Choose a folder", style: .default) { _ in waiting.resume(returning: true) })
            top.present(words, animated: true)
        }
        guard go else { return nil }
        let picker = FolderPicker()
        let url = await withCheckedContinuation { (waiting: CheckedContinuation<URL?, Never>) in
            picker.chosen = { waiting.resume(returning: $0) }
            let screen = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
            screen.delegate = picker
            screen.presentationController?.delegate = picker
            top.present(screen, animated: true)
        }
        withExtendedLifetime(picker) {}
        return url
    }

    private func done(_ url: URL?) {
        chosen?(url)
        chosen = nil
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { done(urls.first) }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { done(nil) }
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { done(nil) }
}
