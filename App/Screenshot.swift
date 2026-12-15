import Photos
import UIKit

/// The screenshot you just took on this device, so it can be pasted on the PC without copying it first. Deck only looks
/// for it when you press the button for pasting, and only at screenshots of the last few minutes.
@MainActor
enum Screenshot {
    private static let sentKey = "sentScreenshot"
    /// How old it may be, in seconds. (GitHub's simulators can take a long time to start.)
    #if DEBUG
    private static let oldest: TimeInterval = 3600
    #else
    private static let oldest: TimeInterval = 600
    #endif
    /// When a screenshot was taken while Deck was open. iOS saves it a few seconds later.
    private static var taken = Date.distantPast
    private static var seen = Date.distantPast  // the same, for the PC's log
    /// The clipboard's number when Deck last looked, and between which moments it got its present contents.
    private static var clipboard = UIPasteboard.general.changeCount
    private static var looked = Date.distantPast
    private static var copiedAfter = Date.distantPast
    private static var copiedBefore = Date.distantPast
    /// What to tell you when a screenshot that Deck saw being taken didn't come in time. Otherwise nil.
    private(set) static var problem: String?

    static func watch() {
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.userDidTakeScreenshotNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                taken = Date()
                seen = taken
            }
        }
        for name in [UIApplication.didBecomeActiveNotification, UIApplication.willResignActiveNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in Task { @MainActor in look() } }
        }
        look()
    }

    /// Notice whether something was copied since the last time. (Only that it happened: this reads nothing.)
    static func look() {
        let now = UIPasteboard.general.changeCount
        if now != clipboard {
            clipboard = now
            copiedAfter = looked
            copiedBefore = Date()
        }
        looked = Date()
    }

    /// The newest screenshot, if it hasn't been pasted yet and nothing was copied after it. Otherwise nil.
    /// "waiting" is called when it has to wait for one that iOS is still saving.
    static func fresh(waiting: () -> Void = {}) async -> UIImage? {
        look()
        problem = nil
        var access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if access == .notDetermined {
            access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            // Until Deck is in front again: only then iOS lets it see what's copied.
            for _ in 0..<20 where UIApplication.shared.applicationState != .active { try? await Task.sleep(nanoseconds: 100_000_000) }
        }
        guard access == .authorized || access == .limited else { return nil }
        // One that was taken in Deck in the last 2 minutes is the one you want, unless something was copied after it.
        // iOS only saves it after a few seconds (later still while its preview is open), so wait for that very one:
        // not an older one that's still there.
        let expecting = Date().timeIntervalSince(taken) < 120 && copiedAfter < taken
        let until = Date().addingTimeInterval(expecting ? 10 : 0)
        var told = false
        while true {
            if let asset = newest(), asset.localIdentifier != UserDefaults.standard.string(forKey: sentKey),
               let date = asset.creationDate, date > copiedAfter, !expecting || date > taken.addingTimeInterval(-3) {
                guard let image = await load(asset) else {
                    problem = "iOS couldn’t open your screenshot. Try again."
                    return nil
                }
                UserDefaults.standard.set(asset.localIdentifier, forKey: sentKey)
                taken = .distantPast
                return image
            }
            if Date() >= until {
                if expecting {
                    problem = "Your screenshot isn’t in Photos yet. Try again in a moment."
                    taken = .distantPast  // the next try takes what's there, or what's copied
                }
                return nil
            }
            if !told {
                told = true
                waiting()
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    /// For the PC's log, when a paste didn't work: what Deck saw, without anything from the pictures themselves.
    static func notes() -> String {
        func ago(_ date: Date) -> String {
            date == .distantPast ? "never" : "\(Int(min(99999, Date().timeIntervalSince(date))))s ago"
        }
        var shot = "none"
        if let asset = newest() {
            shot = ago(asset.creationDate ?? .distantPast)
            if asset.localIdentifier == UserDefaults.standard.string(forKey: sentKey) { shot += " (sent)" }
        }
        let access = PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue
        return "Photos access \(access), newest screenshot \(shot), one taken in Deck \(ago(seen)), copied \(ago(copiedAfter))"
    }

    private static func newest() -> PHAsset? {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "creationDate > %@", Date().addingTimeInterval(-oldest) as NSDate)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 20
        let found = PHAsset.fetchAssets(with: .image, options: options)
        for i in 0..<found.count where found.object(at: i).mediaSubtypes.contains(.photoScreenshot) { return found.object(at: i) }
        return nil
    }

    #if DEBUG
    /// For KeyboardTests.swift: what there was to choose from.
    static func report() -> String {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let found = PHAsset.fetchAssets(with: .image, options: options)
        let first = (0..<min(3, found.count)).map { i -> String in
            let a = found.object(at: i)
            return "\(a.pixelWidth)x\(a.pixelHeight) type \(a.mediaSubtypes.rawValue) \(Int(Date().timeIntervalSince(a.creationDate ?? .distantPast)))s ago"
        }
        return " [access \(PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue), \(found.count) pictures: \(first.joined(separator: ", ")); "
            + "copied \(Int(min(99999, Date().timeIntervalSince(copiedAfter))))s ago]"
    }
    #endif

    private static func load(_ asset: PHAsset) async -> UIImage? {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        return await withCheckedContinuation { waiting in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                waiting.resume(returning: data.flatMap(UIImage.init(data:)))
            }
        }
    }
}
