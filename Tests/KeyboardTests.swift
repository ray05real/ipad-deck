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

    func testKeyboard() {
        fresh("Open")
        picture("1 open, no bar expected")
        type("teh ")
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
