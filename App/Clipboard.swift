import UIKit
import UniformTypeIdentifiers

/// What's copied on this device, ready to be pasted on the PC. It's only read when you press the button for it.
enum Clipboard {
    static let device = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"

    /// Either something to send, or what to tell you instead.
    @MainActor
    static func read(in view: UIView?) async -> (body: [String: Any]?, problem: String) {
        // A screenshot that was just taken goes first: that's usually what you want to show.
        if let picture = await Screenshot.fresh() { return await packed(picture) }
        let board = UIPasteboard.general
        guard board.hasImages || board.hasStrings || board.hasURLs else {
            return (nil, "There’s nothing copied on this \(device) yet. Take a screenshot, or copy a text, a link or a picture first.")
        }
        // iOS may ask for permission here. If it isn't given, it hands over nothing.
        if board.hasImages, let image = board.image { return await packed(image) }
        if let text = board.string ?? board.url?.absoluteString, !text.isEmpty { return (["text": text], "") }
        // Apple's own Paste button needs no permission: tapping it is the permission.
        if let view, let copied = await PasteButton.ask(in: view) {
            if let image = copied as? UIImage { return await packed(image) }
            if let text = copied as? String, !text.isEmpty { return (["text": text], "") }
        }
        return (nil, "Nothing was pasted. You can always allow it in Settings › Apps › Deck › Paste from Other Apps.")
    }

    @MainActor
    private static func packed(_ image: UIImage) async -> (body: [String: Any]?, problem: String) {
        let body = await Task.detached(priority: .userInitiated) { pack(image) }.value
        return (body, "That picture couldn’t be read.")
    }

    /// A picture as plain pixels, zipped, which the PC can read without any extras.
    private static func pack(_ image: UIImage) -> [String: Any]? {
        let full = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        guard full.width >= 1, full.height >= 1 else { return nil }
        let shrink = min(1, 2800 / max(full.width, full.height))
        let width = max(1, Int(full.width * shrink)), height = max(1, Int(full.height * shrink))
        var pixels = Data(count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { memory -> Bool in
            let order = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue  // B, G, R, A
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: memory.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space, bitmapInfo: order) else { return false }
            let area = CGRect(x: 0, y: 0, width: width, height: height)
            context.setFillColor(UIColor.white.cgColor)
            context.fill(area)
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(context)
            image.draw(in: area)
            UIGraphicsPopContext()
            return true
        }
        guard drawn, let small = try? (pixels as NSData).compressed(using: .zlib) else { return nil }
        return ["image": (small as Data).base64EncodedString(), "width": width, "height": height]
    }
}

/// Apple's Paste button, shown for a moment in front of the panel. Tapping next to it closes it.
final class PasteButton: UIView {
    private var answer: ((Any?) -> Void)?

    static func ask(in view: UIView) async -> Any? {
        await withCheckedContinuation { waiting in
            let button = PasteButton(frame: view.bounds)
            button.answer = { waiting.resume(returning: $0) }
            view.addSubview(button)
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backgroundColor = UIColor.black.withAlphaComponent(0.55)
        pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [
            UTType.image.identifier, UTType.url.identifier, UTType.plainText.identifier, UTType.utf8PlainText.identifier])

        let look = UIPasteControl.Configuration()
        look.displayMode = .iconAndLabel
        look.cornerStyle = .large
        look.baseBackgroundColor = .systemBlue
        look.baseForegroundColor = .white
        let control = UIPasteControl(configuration: look)
        control.target = self
        let words = UILabel()
        words.text = "Tap to paste on your PC"
        words.textColor = .white
        words.font = .preferredFont(forTextStyle: .headline)
        let stack = UIStackView(arrangedSubviews: [words, control])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            // High enough to stay above the keyboard, also when an iPhone is sideways.
            stack.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 34),
            control.widthAnchor.constraint(greaterThanOrEqualToConstant: 150),
            control.heightAnchor.constraint(greaterThanOrEqualToConstant: 50),
        ])
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(closed)))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func closed() { finish(nil) }

    private func finish(_ copied: Any?) {
        answer?(copied)
        answer = nil
        removeFromSuperview()
    }

    override func paste(itemProviders: [NSItemProvider]) {
        if let picture = itemProviders.first(where: { $0.canLoadObject(ofClass: UIImage.self) }) {
            _ = picture.loadObject(ofClass: UIImage.self) { image, _ in DispatchQueue.main.async { self.finish(image) } }
        } else if let words = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) {
            _ = words.loadObject(ofClass: NSString.self) { text, _ in DispatchQueue.main.async { self.finish(text as? String) } }
        } else if let link = itemProviders.first(where: { $0.canLoadObject(ofClass: NSURL.self) }) {
            _ = link.loadObject(ofClass: NSURL.self) { url, _ in DispatchQueue.main.async { self.finish((url as? URL)?.absoluteString) } }
        } else {
            finish(nil)
        }
    }
}
