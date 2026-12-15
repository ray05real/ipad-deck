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
    /// When Deck last went behind something (another app, a screenshot's preview), and when it came back.
    private static var away = Date.distantPast
    private static var back = Date.distantPast
    /// The clipboard changed while a screenshot that Deck saw was being made: maybe iOS itself, not you copying.
    private static var copiedWithShot = false
    /// What the last paste chose, and why, for the PC's log. Nothing from what was copied.
    private(set) static var decision = ""

    static func watch() {
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.userDidTakeScreenshotNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                taken = Date()
                seen = taken
            }
        }
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                look()
                away = Date()
            }
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                look()
                back = Date()
            }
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
            copiedWithShot = looked >= taken.addingTimeInterval(-1) && looked <= taken.addingTimeInterval(30)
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
        guard access == .authorized || access == .limited else {
            decision = "no screenshot: Deck may not look at Photos [\(notes())]"
            return nil
        }
        let began = Date()
        // One that was taken in Deck in the last 2 minutes is the one you want, unless something was copied after it.
        // (A change of the clipboard while its preview was open, that isn't a picture, was most likely iOS itself.)
        // iOS only saves it after a few seconds, later still while its preview is open: so wait for that very one, not an
        // older one that's still there.
        let copiedLater = copiedAfter >= taken && !(copiedWithShot && !UIPasteboard.general.hasImages)
        let expecting = began.timeIntervalSince(taken) < 120 && !copiedLater
        // Back from another app just now, with nothing new copied there: a screenshot taken there may still be on its way.
        var returned = !expecting && began.timeIntervalSince(back) < 20 && copiedAfter < away.addingTimeInterval(-1)
        var since = expecting ? taken.addingTimeInterval(-3) : returned ? away.addingTimeInterval(-1) : copiedAfter
        let until = began.addingTimeInterval(expecting ? 10 : returned ? 5 : 0)
        let why = expecting ? "taken in Deck" : returned ? "maybe taken elsewhere just now" : "any new one"
        var told = false
        while true {
            if let asset = newest(), asset.localIdentifier != UserDefaults.standard.string(forKey: sentKey),
               let date = asset.creationDate, date > since {
                guard let image = await load(asset) else {
                    problem = "iOS couldn’t open your screenshot. Try again."
                    decision = "screenshot (\(why)) couldn't be opened [\(notes(began))]"
                    return nil
                }
                UserDefaults.standard.set(asset.localIdentifier, forKey: sentKey)
                taken = .distantPast
                decision = "sent the screenshot (\(why)) [\(notes(began))]"
                return image
            }
            if Date() >= until {
                if returned {  // none from just now: then an older one that's still there, as before
                    returned = false
                    since = copiedAfter
                    continue
                }
                if expecting {
                    problem = "Your screenshot isn’t in Photos yet. Try again in a moment."
                    decision = "screenshot (\(why)) didn't arrive [\(notes(began))]"
                    taken = .distantPast  // the next try takes what's there, or what's copied
                } else {
                    decision = "no screenshot (\(why)), so what's copied [\(notes(began))]"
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

    private static func ago(_ date: Date) -> String {
        date == .distantPast ? "never" : "\(Int(min(99999, Date().timeIntervalSince(date))))s ago"
    }

    /// For the PC's log: what Deck saw, without anything from the pictures or what was copied.
    static func notes(_ began: Date? = nil) -> String {
        var shot = "none"
        if let asset = newest() {
            shot = ago(asset.creationDate ?? .distantPast)
            if asset.localIdentifier == UserDefaults.standard.string(forKey: sentKey) { shot += " (sent)" }
        }
        let access = PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue
        let waited = began.map { String(format: ", waited %.1fs", Date().timeIntervalSince($0)) } ?? ""
        return "Photos access \(access), newest screenshot \(shot), one taken in Deck \(ago(seen)), back in Deck \(ago(back)), "
            + "copied \(ago(copiedAfter))" + (copiedWithShot ? " (while a screenshot was made)" : "") + waited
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
