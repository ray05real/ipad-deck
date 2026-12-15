import Photos
import UIKit
import UniformTypeIdentifiers

/// The other way: what's copied on the PC comes to this device's clipboard. Files can be saved, too: photos and videos in
/// your photos, everything else wherever you want in Files. Nothing of that is Deck's, so it stays if Deck is deleted.
@MainActor
final class Fetched {
    static let shared = Fetched()

    private(set) var files: [URL] = []
    private static let place = FileManager.default.temporaryDirectory.appendingPathComponent("from the PC", isDirectory: true)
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

    /// Photos and videos go to your photos. For everything else, iOS asks where to put it.
    func save(over view: UIView?) async -> [String: Any] {
        guard !files.isEmpty else { return words("That isn’t here anymore. Press the button again.") }
        var toFiles: [URL] = [], inPhotos = 0, refused = false
        for file in files {
            let type = UTType(filenameExtension: file.pathExtension) ?? .data
            guard type.conforms(to: .image) || type.conforms(to: .movie) else { toFiles.append(file); continue }
            switch await Self.addToPhotos(file, video: type.conforms(to: .movie)) {
            case .done: inPhotos += 1
            case .refused: refused = true; toFiles.append(file)
            case .unknown: toFiles.append(file)  // a kind that Photos can't open
            }
        }
        var said: [String] = []
        if inPhotos > 0 { said.append(inPhotos == 1 ? "Saved to your photos." : "\(inPhotos) saved to your photos.") }
        if !toFiles.isEmpty {
            guard let view else { return words("That didn’t work.") }
            switch await SaveScreen.ask(toFiles, over: view) {
            case .saved: said.append((toFiles.count == 1 ? "“\(toFiles[0].lastPathComponent)” is" : "\(toFiles.count) files are") + " saved in Files." + (refused ? " (Deck may not add to your photos: you can change that in Settings.)" : ""))
            case .closed: said.append("If you pressed Save there, it’s in Files.")
            case .cancelled: return ["ok": inPhotos > 0, "cancelled": inPhotos == 0, "said": said.joined(separator: " ")]
            }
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
    /// For KeyboardTests.swift: saving a file that's made up.
    func saveTest(over view: UIView?) async -> [String: Any] {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Try \(Int.random(in: 1000...9999)).pdf")
        try? Data("%PDF-1.4".utf8).write(to: file)
        files = [file]
        return await save(over: view)
    }
    #endif
}

/// iOS's own screen for saving files somewhere. iOS does the saving itself, so this also works in an app that was signed by
/// someone else. (Keeping a folder you chose doesn't: "Open" does nothing then, because iOS only gives a folder to an app
/// whose signature has the same name.)
@MainActor
private final class SaveScreen: NSObject, UIDocumentPickerDelegate {
    enum Answer { case saved, cancelled, closed }
    private var answer: ((Answer) -> Void)?

    static func ask(_ files: [URL], over view: UIView) async -> Answer {
        guard var top = view.window?.rootViewController else { return .cancelled }
        while let next = top.presentedViewController { top = next }
        let me = SaveScreen(), screen = UIDocumentPickerViewController(forExporting: files, asCopy: true)
        screen.shouldShowFileExtensions = true
        screen.delegate = me
        let result = await withCheckedContinuation { (waiting: CheckedContinuation<Answer, Never>) in
            me.answer = { waiting.resume(returning: $0) }
            top.present(screen, animated: true)
            Task {  // if iOS closes it without a word (it can take a moment to open)
                for _ in 0..<40 where screen.presentingViewController == nil { try? await Task.sleep(nanoseconds: 250_000_000) }
                repeat { try? await Task.sleep(nanoseconds: 500_000_000) } while screen.presentingViewController != nil
                try? await Task.sleep(nanoseconds: 500_000_000)
                me.done(.closed)
            }
        }
        withExtendedLifetime(me) {}
        return result
    }

    private func done(_ what: Answer) {
        answer?(what)
        answer = nil
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { done(.saved) }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { done(.cancelled) }
}
