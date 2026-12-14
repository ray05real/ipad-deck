import UIKit

/// What's copied on this device, ready to be pasted on the PC. It's only read when you press the button for it.
enum Clipboard {
    static let device = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"

    /// Either something to send, or what to tell you instead.
    @MainActor
    static func read() async -> (body: [String: Any]?, problem: String) {
        let board = UIPasteboard.general
        guard board.hasImages || board.hasStrings || board.hasURLs else {
            return (nil, "There’s nothing copied on this \(device) yet. Copy a text, a link or a picture first.")
        }
        // iOS may ask for permission here. If that's refused, it hands over nothing.
        if board.hasImages, let image = board.image {
            let packed = await Task.detached(priority: .userInitiated) { pack(image) }.value
            return (packed, "That picture couldn’t be read.")
        }
        if let text = board.string ?? board.url?.absoluteString, !text.isEmpty { return (["text": text], "") }
        return (nil, "Deck isn’t allowed to paste. Allow it in Settings › Apps › Deck › Paste from Other Apps.")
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
