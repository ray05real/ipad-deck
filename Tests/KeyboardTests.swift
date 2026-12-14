import XCTest

/// Types on the on-screen keyboard like a person would, and checks what would arrive on the PC.
final class KeyboardTests: XCTestCase {
    private let app = XCUIApplication()
    private var notes = ""

    override func setUp() {
        continueAfterFailure = true
        app.launchArguments = ["-keyboard-test"]
        app.launch()
        XCTAssertTrue(app.webViews.buttons["Open"].waitForExistence(timeout: 30))
    }

    private func picture(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func text(_ start: String) -> String {
        app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", start)).firstMatch.label
    }

    private func press(_ name: String) { app.webViews.buttons[name].tap() }

    private func type(_ words: String) {
        for c in words {
            let names = c == " " ? ["space", "Space"] : c == "\n" ? ["Return", "return", "go"] : [String(c), String(c).uppercased()]
            let keys = app.keyboards.firstMatch
            for name in names {
                let key = keys.keys[name].exists ? keys.keys[name] : keys.buttons[name]
                if key.exists { key.tap(); break }
            }
        }
        Thread.sleep(forTimeInterval: 0.6)
    }

    private func check(_ name: String, _ expected: String) {
        let now = text("PC:")
        let line = "\(name): \(now)   \(text("LOG:"))"
        print("DECK \(line)")
        XCTAssertEqual(now, "PC:" + expected + "|", name)
    }

    private func fresh(_ button: String) {
        press("Nothing")
        press(button)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 15), "the keyboard opened")
        Thread.sleep(forTimeInterval: 1)
    }

    private var sideways: Bool { app.windows.firstMatch.frame.width > app.windows.firstMatch.frame.height }

    private func turned(_ wanted: Bool, _ name: String) {
        let until = Date().addingTimeInterval(8)
        while sideways != wanted, Date() < until { Thread.sleep(forTimeInterval: 0.3) }
        Thread.sleep(forTimeInterval: 1)
        print("DECK \(name): sideways \(sideways)   \(text("LOG:"))")
        XCTAssertEqual(sideways, wanted, name)
    }

    private func clip(_ name: String, _ expected: String) {
        press("Nothing")
        press("Clip")
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow Paste"]
        let apples = app.buttons["Paste"].firstMatch
        let soon = Date().addingTimeInterval(8)
        while Date() < soon, !text("LOG:").contains(":", after: "LOG:") {
            if allow.exists { print("DECK iOS asks for permission"); allow.tap(); break }
            if apples.exists { print("DECK Apple's Paste button shows"); picture("8 \(name)"); apples.tap(); break }
            Thread.sleep(forTimeInterval: 0.3)
        }
        let until = Date().addingTimeInterval(10)
        while !text("LOG:").contains(":", after: "LOG:"), Date() < until { Thread.sleep(forTimeInterval: 0.3) }
        print("DECK \(name): \(text("LOG:"))")
        XCTAssertTrue(text("LOG:").contains(expected), name)
    }

    /// A screenshot that was just taken (see make_screenshot.py) goes before what's copied, once.
    func testAScreenshot() {
        app.terminate()
        UIPasteboard.general.string = "copied earlier"
        app.launch()  // what was copied before that counts as older
        XCTAssertTrue(app.webViews.buttons["Open"].waitForExistence(timeout: 30))
        clip("a new screenshot", "picture:60x90:21600:top=0,0,25")  // (255, or 254 after matching the colors)
    }

    /// Saving a file with iOS's own screen for that.
    func testSaving() {
        for button in ["Cancel", "Save"] {
            press("Nothing")
            press("Keep")
            Thread.sleep(forTimeInterval: 5)
            picture("9 \(button)")
            let there = app.navigationBars.buttons[button].firstMatch, anywhere = app.buttons[button].firstMatch
            let key = there.waitForExistence(timeout: 20) ? there : anywhere
            print("DECK the save screen has \(button): \(key.exists), buttons: \(app.buttons.allElementsBoundByIndex.prefix(30).map(\.label))")
            XCTAssertTrue(key.exists, button)
            if key.exists { key.tap() }
            let until = Date().addingTimeInterval(20)
            while !text("LOG:").contains("save:"), Date() < until { Thread.sleep(forTimeInterval: 0.4) }
            print("DECK after \(button): \(text("LOG:"))")
            XCTAssertTrue(text("LOG:").contains(button == "Save" ? "saved in Files" : "cancelled"), button)
        }
    }

    /// What's copied on the device, ready for the PC.
    func testPaste() {
        UIPasteboard.general.string = "https://example.com/a?b=1"
        clip("a copied link", "clip:https://example.com/a?b=1")
        let size = CGSize(width: 40, height: 30), format = UIGraphicsImageRendererFormat()
        format.scale = 1
        UIPasteboard.general.image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor(red: 1, green: 0, blue: 0, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 15))
            UIColor(red: 0, green: 0, blue: 1, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 15, width: 40, height: 15))
        }
        clip("a copied picture, red above blue", "picture:40x30:4800:top=0,0,255:bottom=255,0,0")
    }

    /// The iPhone app's own orientation lock.
    func testTurning() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "only on an iPhone")
        XCUIDevice.shared.orientation = .portrait
        turned(false, "held upright")
        press("Side")
        turned(true, "stay sideways, while held upright")
        picture("6 sideways")
        press("Open")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 15), "the keyboard opened sideways")
        Thread.sleep(forTimeInterval: 1)
        picture("7 sideways with keyboard")
        press("Shut")
        XCUIDevice.shared.orientation = .landscapeLeft
        turned(true, "turned around")
        XCUIDevice.shared.orientation = .portrait
        turned(true, "and upright again: still sideways")
        app.terminate()
        app.launch()
        XCTAssertTrue(app.webViews.buttons["Open"].waitForExistence(timeout: 30))
        turned(true, "still sideways after starting again")
        press("Up")
        turned(false, "stay upright")
        XCUIDevice.shared.orientation = .landscapeLeft
        turned(false, "held sideways: still upright")
        press("Free")
        turned(true, "turns by itself again")
        XCUIDevice.shared.orientation = .portrait
        turned(false, "and back")
    }

    func testKeyboard() {
        fresh("Open")
        picture("1 open, no bar expected")
        type("teh")
        Thread.sleep(forTimeInterval: 0.8)
        picture("1b in the middle of a word, no bubble expected")
        type(" ")
        check("autocorrect with a capital", "The ")
        type("dont ")
        check("autocorrect, second word", "The don't ")
        picture("2 after typing")
        type("recieve\n")
        check("autocorrect on return", "The don't receive⏎")
        type("ok")
        check("after return", "The don't receive⏎Ok")
        for _ in 0..<4 { app.keyboards.firstMatch.keys["delete"].tap() }
        Thread.sleep(forTimeInterval: 0.5)
        check("deleting past what was typed", "The don't receiv")

        fresh("Open")
        type("hello")
        let space = app.keyboards.firstMatch.keys["space"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        space.press(forDuration: 1.2, thenDragTo: space.withOffset(CGVector(dx: -60, dy: 0)))
        Thread.sleep(forTimeInterval: 1)
        let moved = text("PC:")
        print("DECK holding the space bar and sliding left: \(moved)   \(text("LOG:"))")
        picture("2b after moving the cursor")
        XCTAssertFalse(moved.hasSuffix("|"), "the cursor moved")
        XCTAssertEqual(moved.filter { $0 != "|" }, "PC:Hello", "the text stayed the same")
        type("x")
        print("DECK and typing there: \(text("PC:"))   \(text("LOG:"))")
        XCTAssertEqual(text("PC:"), moved.replacingOccurrences(of: "|", with: "x|"), "typing where the cursor is")

        fresh("Middle")
        type("hello ")
        check("in the middle of a sentence", "hello ")

        fresh("Plain")
        type("teh ")
        check("no autocorrect", "teh ")
        picture("3 plain")

        fresh("Open")
        press("Nothing")
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(app.keyboards.firstMatch.exists, "tapping the panel keeps the keyboard open")
        press("Shut")
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "the keyboard closes")
        print("DECK log: \(text("LOG:"))")

        fresh("Suggest")
        type("hel")
        picture("4 with suggestions, to compare")
        press("Shut")
        Thread.sleep(forTimeInterval: 1.5)

        app.webViews.textFields.firstMatch.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 15), "the keyboard opened for the page itself")
        Thread.sleep(forTimeInterval: 1)
        picture("5 web box, no bar expected")
    }
}

private extension String {
    func contains(_ part: String, after start: String) -> Bool { dropFirst(start.count).contains(part) }
}
