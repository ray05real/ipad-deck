import SwiftUI
import UIKit

/// Deck's own orientation lock for the iPhone. The iPhone's lock only knows "upright", and turning is either free or
/// not. This keeps the screen the way you chose, also sideways, whether the iPhone's lock is on or off.
/// (The iPad's own lock already does this, so there it isn't needed.)
enum Turn: String {
    case auto, up, left, right

    private static let key = "turn"

    static var now: Turn { Turn(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .auto }

    var mask: UIInterfaceOrientationMask {
        switch self {
        case .auto: return .allButUpsideDown
        case .up: return .portrait
        case .left: return .landscapeLeft
        case .right: return .landscapeRight
        }
    }

    @MainActor
    static func set(_ new: Turn, in scene: UIWindowScene?) {
        UserDefaults.standard.set(new.rawValue, forKey: key)
        guard let scene else { return }
        for window in scene.windows { window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations() }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: new.mask)) { _ in }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .phone ? Turn.now.mask : .all
    }
}
