import UIKit
import WebKit

/// The keyboard for typing on the PC. It's an ordinary text box that stays out of sight behind the panel, so the
/// device's own keyboard works as it does everywhere else: autocorrect, capitals, dictation, swiping, emoji.
/// Every change goes to the panel, which works out what to type on the PC.
final class Typer: UITextView, UITextViewDelegate {
    /// Passes something on to the panel.
    var tell: (([String: Any]) -> Void)?
    /// The keyboard opened or closed.
    var changed: (() -> Void)?

    /// Counts every time the text starts over, so the panel knows which text a change belongs to.
    private var round = 0
    private var start = ""
    private var suggestions = false
    private var held: Set<UIKeyboardHIDUsage> = []
    private var repeating: Task<Void, Never>?

    init() {
        super.init(frame: .zero, textContainer: nil)
        delegate = self
        backgroundColor = .clear
        textColor = .clear
        tintColor = .clear
        isScrollEnabled = true
        keyboardAppearance = .dark
        font = .systemFont(ofSize: 17)
        accessibilityElementsHidden = true
        // These would change what was typed in ways that don't suit a PC (like curly quotes), or that can't be seen here.
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        inlinePredictionType = .no
        if #available(iOS 18.0, *) { writingToolsBehavior = .none }
        // The bar above the iPad's keyboard, with undo, redo and paste.
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
        hideSuggestions()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: What the panel asks for

    func open(_ options: [String: Any]) {
        let correct: UITextAutocorrectionType = options["autocorrect"] as? Bool == false ? .no : .default
        let capitals: UITextAutocapitalizationType = options["capitals"] as? Bool == false ? .none : .sentences
        let suggest = options["suggestions"] as? Bool == true
        let different = correct != autocorrectionType || capitals != autocapitalizationType || suggest != suggestions
        autocorrectionType = correct
        spellCheckingType = correct == .no ? .no : .default
        autocapitalizationType = capitals
        suggestions = suggest
        hideSuggestions()
        clear(options["start"] as? String ?? "")
        if !isFirstResponder { becomeFirstResponder() } else if different { reloadInputViews() }
    }

    /// Start over with an empty text. A "start" of ", " makes the keyboard see the middle of a sentence.
    func clear(_ start: String) {
        round += 1
        self.start = start
        text = start
        selectedRange = NSRange(location: (start as NSString).length, length: 0)
    }

    func close() { if isFirstResponder { resignFirstResponder() } }

    /// Autocorrect without the row of suggestions above the keyboard. iOS has no official switch for that per app, so
    /// this asks politely and changes nothing if this version of iOS doesn't know it.
    private func hideSuggestions() {
        let getter = NSSelectorFromString("textInputTraits")
        guard responds(to: getter), let traits = perform(getter)?.takeUnretainedValue() as? NSObject else { return }
        for name in ["hidePrediction", "disablePrediction"] {
            let setter = NSSelectorFromString("set" + name.prefix(1).uppercased() + name.dropFirst() + ":")
            if traits.responds(to: setter) { traits.setValue(!suggestions, forKey: name) }
        }
    }

    // MARK: Typing

    func textViewDidChange(_ textView: UITextView) {
        let now = text ?? ""
        tell?(["text": now, "round": round, "start": start])
        if now.contains("\n") || now.utf16.count > 4000 { clear("") }
    }

    /// With nothing left here, there may still be something to delete on the PC.
    override var hasText: Bool { true }
    override func deleteBackward() {
        if text.isEmpty { tell?(["key": "backspace"]) } else { super.deleteBackward() }
    }

    /// The text cursor always stays at the end: the PC's is at the end of what was typed, too.
    func textViewDidChangeSelection(_ textView: UITextView) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.markedTextRange == nil, self.selectedRange.length == 0 else { return }
            let end = (self.text as NSString).length
            if self.selectedRange.location != end { self.selectedRange = NSRange(location: end, length: 0) }
        }
    }

    func textViewDidBeginEditing(_ textView: UITextView) { changed?() }
    func textViewDidEndEditing(_ textView: UITextView) { stopRepeating(); changed?() }

    // Undoing here would do something else than undoing on the PC.
    override var undoManager: UndoManager? { nil }
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
    override var inputAccessoryView: UIView? {
        get { nil }
        set {}
    }

    // MARK: A real keyboard, attached to the device

    private static let special: [UIKeyboardHIDUsage: String] = [
        .keyboardEscape: "esc", .keyboardTab: "tab", .keyboardLeftArrow: "left", .keyboardRightArrow: "right",
        .keyboardUpArrow: "up", .keyboardDownArrow: "down", .keyboardDeleteForward: "delete", .keyboardHome: "home",
        .keyboardEnd: "end", .keyboardPageUp: "pageup", .keyboardPageDown: "pagedown",
        .keyboardF1: "f1", .keyboardF2: "f2", .keyboardF3: "f3", .keyboardF4: "f4", .keyboardF5: "f5", .keyboardF6: "f6",
        .keyboardF7: "f7", .keyboardF8: "f8", .keyboardF9: "f9", .keyboardF10: "f10", .keyboardF11: "f11", .keyboardF12: "f12",
    ]

    /// Keys that mean something else than typing, like the arrows, and shortcuts like Cmd+C (Ctrl+C on the PC).
    private func shortcut(_ key: UIKey) -> [String: Any]? {
        let flags = key.modifierFlags
        let control = flags.contains(.control) || flags.contains(.command)
        var name = Self.special[key.keyCode]
        if name == nil, control {
            let letter = key.charactersIgnoringModifiers.lowercased()
            if letter.count == 1, let c = letter.first, c.isASCII, c.isLetter || c.isNumber { name = letter }
        }
        guard let name else { return nil }
        var mods: [String] = []
        if control { mods.append("ctrl") }
        if flags.contains(.alternate) { mods.append("alt") }
        if flags.contains(.shift) { mods.append("shift") }
        return ["key": name, "mods": mods]
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var others = presses
        for press in presses {
            guard let key = press.key, let message = shortcut(key) else { continue }
            others.remove(press)
            held.insert(key.keyCode)
            tell?(message)
            repeating?.cancel()
            repeating = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 450_000_000)
                while !Task.isCancelled, let self, self.isFirstResponder {
                    self.tell?(message)
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }
        }
        if !others.isEmpty { super.pressesBegan(others, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let others = release(presses)
        if !others.isEmpty { super.pressesEnded(others, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let others = release(presses)
        if !others.isEmpty { super.pressesCancelled(others, with: event) }
    }

    private func release(_ presses: Set<UIPress>) -> Set<UIPress> {
        presses.filter { press in
            guard let code = press.key?.keyCode, held.remove(code) != nil else { return true }
            stopRepeating()
            return false
        }
    }

    private func stopRepeating() {
        repeating?.cancel()
        repeating = nil
    }
}

/// The page with the panel. Its own text boxes (for a button's name, or the search) get no bar above the keyboard
/// either, and tapping the panel doesn't close the keyboard that types on the PC.
final class PanelWebView: WKWebView {
    weak var typer: Typer?

    override var inputAccessoryView: UIView? { nil }

    override var inputAssistantItem: UITextInputAssistantItem {
        let item = super.inputAssistantItem
        if !item.leadingBarButtonGroups.isEmpty { item.leadingBarButtonGroups = [] }
        if !item.trailingBarButtonGroups.isEmpty { item.trailingBarButtonGroups = [] }
        return item
    }

    override func becomeFirstResponder() -> Bool {
        typer?.isFirstResponder == true ? false : super.becomeFirstResponder()
    }
}

/// The panel, with the keyboard's text box behind it.
final class PanelContainer: UIView {
    let web: PanelWebView
    let typer = Typer()
    private var height: CGFloat = 0
    private var told: (Bool, CGFloat)?

    init(web: PanelWebView) {
        self.web = web
        super.init(frame: .zero)
        web.typer = typer
        addSubview(typer)
        addSubview(web)
        typer.tell = { [weak self] in self?.tell($0) }
        typer.changed = { [weak self] in self?.report() }
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardMoved),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        web.frame = bounds
        typer.frame = CGRect(x: 20, y: safeAreaInsets.top + 10, width: max(100, min(500, bounds.width - 40)), height: 60)
    }

    func tell(_ event: [String: Any]) {
        web.callAsyncJavaScript("window.deckKeyboard?.(event)", arguments: ["event": event], in: nil, in: .page, completionHandler: nil)
    }

    /// How much of the panel the keyboard covers. A floating keyboard can be moved out of the way, so it doesn't count.
    @objc private func keyboardMoved(_ note: Notification) {
        guard let window, let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        let frame = convert(end, from: window.screen.coordinateSpace)
        height = frame.maxY >= bounds.maxY - 2 ? max(0, bounds.maxY - frame.minY) : 0
        report()
    }

    private func report() {
        let open = typer.isFirstResponder
        let now = (open, open ? height : 0)
        if let told, told == now { return }
        told = now
        tell(["open": now.0, "covers": Double(now.1)])
    }

    /// A new page doesn't know yet whether the keyboard is open.
    func show(_ html: String) {
        typer.close()
        told = nil
        web.loadHTMLString(html, baseURL: nil)
    }
}
