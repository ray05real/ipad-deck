import CryptoKit
import SwiftUI
import UIKit
import WebKit

/// Shows the panel that came from the PC. The panel can't reach the network itself: it can only ask this app to pass
/// things on to the PC, which goes through the encrypted connection.
struct PanelView: UIViewRepresentable {
    let html: String
    let deck: DeckClient

    func makeCoordinator() -> Coordinator { Coordinator(deck: deck) }

    func makeUIView(context: Context) -> PanelContainer {
        let settings = WKWebViewConfiguration()
        settings.websiteDataStore = .nonPersistent()
        settings.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "deck")
        // Tells the panel what this app can do: its own keyboard (Keyboard.swift), pasting what's copied on this device
        // (Clipboard.swift), and on an iPhone, its own orientation lock (Turn.swift).
        let turn = UIDevice.current.userInterfaceIdiom == .phone ? 1 : 0
        settings.userContentController.addUserScript(
            WKUserScript(source: "window.deckApp = { keyboard: 1, paste: 1, files: 1, fetch: 1, turn: \(turn), name: '\(Clipboard.device)' };", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let web = PanelWebView(frame: .zero, configuration: settings)
        web.navigationDelegate = context.coordinator
        web.isOpaque = false
        web.backgroundColor = UIColor(Color.deckBackground)
        web.scrollView.backgroundColor = UIColor(Color.deckBackground)
        web.scrollView.isScrollEnabled = false
        web.scrollView.bounces = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.allowsLinkPreview = false
        let view = PanelContainer(web: web)
        context.coordinator.view = view
        return view
    }

    func updateUIView(_ view: PanelContainer, context: Context) {
        guard context.coordinator.shown != html else { return }
        context.coordinator.shown = html
        view.show(html)
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
        let deck: DeckClient
        weak var view: PanelContainer?
        var shown: String?
        private let haptic = UIImpactFeedbackGenerator(style: .medium)

        init(deck: DeckClient) { self.deck = deck }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) async -> (Any?, String?) {
            guard let body = message.body as? [String: Any] else { return (nil, "bad message") }
            if body["haptic"] != nil {
                haptic.impactOccurred()
                return ("", nil)
            }
            if let wanted = body["keyboard"] as? String {
                switch wanted {
                case "open": view?.typer.open(body)
                case "clear": view?.typer.clear(body["start"] as? String ?? "")
                default: view?.typer.close()
                }
                return ("", nil)
            }
            if let wanted = body["turn"] as? String {  // anything else only asks how it's set
                if let turn = Turn(rawValue: wanted) { Turn.set(turn, in: view?.window?.windowScene) }
                return (Turn.now.rawValue, nil)
            }
            #if DEBUG
            if body["paste"] as? String == "test" {  // for KeyboardTest.swift: show what would be sent
                switch await Clipboard.read(in: view) {
                case .body(let body): return (words(body), nil)
                case .files(let files): return (words(["text": "files " + files.map(\.name).joined(separator: ", ")]), nil)
                case .problem(let problem): return (words(["error": problem + Screenshot.report()]), nil)
                }
            }
            if body["saveTest"] != nil { return (words(await Fetched.shared.saveTest(over: view)), nil) }
            if body["gotTest"] != nil {  // for ios_send.py: what arrived, and what's on the clipboard now
                let sums = Fetched.shared.files.map { SHA256.hash(data: (try? Data(contentsOf: $0)) ?? Data()).map { String(format: "%02x", $0) }.joined() }
                return (words(["sums": sums, "clipboard": UIPasteboard.general.types, "text": UIPasteboard.general.string ?? ""]), nil)
            }
            if let size = body["sendTest"] as? Int {  // for ios_send.py: a file that's made up, through everything but the choosing
                let made = FileManager.default.temporaryDirectory.appendingPathComponent("Made up.mov")
                var bytes = Data(count: size)
                for i in stride(from: 0, to: size, by: 97) { bytes[i] = UInt8(truncatingIfNeeded: i / 97) }
                try? bytes.write(to: made)
                let provider = NSItemProvider(contentsOf: made)
                provider?.suggestedName = "Made up"
                let isFile = provider.map { Outgoing.isFile($0) } ?? false
                let files = await Outgoing.load([provider].compactMap { $0 })
                var answer = await deck.send(files) { self.sending($0) }
                answer["isFile"] = isFile
                return (words(answer), nil)
            }
            #endif
            if body["paste"] != nil { return (await paste(), nil) }
            if let what = body["pick"] as? String { return (await pick(what), nil) }
            if body["fetch"] != nil { return (words(await Fetched.shared.get(from: deck) { self.sending($0) }), nil) }
            if let what = body["got"] as? String {
                return (words(what == "save" ? await Fetched.shared.save(over: view) : Fetched.shared.share(over: view)), nil)
            }
            if body["stopSending"] != nil {
                deck.stopped = true
                return ("", nil)
            }
            if body["scan"] != nil {
                deck.scanning = true
                return ("", nil)
            }
            guard let path = body["path"] as? String, !path.isEmpty, path.allSatisfy({ $0.isASCII && $0.isLetter }),
                  let text = body["body"] as? String else { return (nil, "bad message") }
            do {
                let answer = try await deck.request(path, Data(text.utf8))
                return (String(decoding: answer, as: UTF8.self), nil)
            } catch {
                return (nil, "offline")
            }
        }

        private func words(_ answer: [String: Any]) -> String {
            (try? JSONSerialization.data(withJSONObject: answer)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        }

        /// Shows how far sending is. nil = it's done.
        private func sending(_ what: [String: Any]?) {
            view?.web.callAsyncJavaScript("window.deckSending?.(what)", arguments: ["what": what ?? NSNull()], in: nil, in: .page, completionHandler: nil)
        }

        /// Sends what's copied on this device to the PC, which pastes it. Returns the PC's answer.
        private func paste() async -> String {
            let copied = await Clipboard.read(in: view, waiting: { self.sending(["text": "Waiting for your screenshot…", "part": 0]) }) {
                self.sending(["text": "Getting it ready…", "part": 0])
            }
            var what = "files"
            if case .problem(let problem) = copied { what = "nothing, it said: " + problem }
            if case .body(let body) = copied { what = body["image"] != nil ? "a picture" : "a text" }
            let note = ["text": "Paste: \(what). \(Screenshot.decision)"]  // for Deck's log: what was chosen, and why
            if let data = try? JSONSerialization.data(withJSONObject: note) { _ = try? await deck.request("note", data) }
            switch copied {
            case .problem(let problem):
                return words(["ok": false, "error": problem])
            case .files(let files):
                return await send(files)
            case .body(let body):
                guard let data = try? JSONSerialization.data(withJSONObject: body) else { return words(["ok": false, "error": "That couldn’t be read."]) }
                _ = try? await deck.request("ping", Data("{}".utf8))  // the PC only takes big messages in a conversation that's going
                guard let answer = try? await deck.request("paste", data) else {
                    return words(["ok": false, "error": "Can’t reach your PC."])
                }
                return String(decoding: answer, as: UTF8.self)
            }
        }

        /// Choose photos, videos or files on this device, and paste them on the PC.
        private func pick(_ what: String) async -> String {
            guard let view else { return "{}" }
            let files = await FilePicker.ask(what, over: view) { self.sending(["text": "Getting it ready…", "part": 0]) }
            guard !files.isEmpty else { return words(["ok": false, "cancelled": true]) }
            return await send(files)
        }

        private func send(_ files: [Outgoing]) async -> String {
            defer { Outgoing.tidy() }
            return words(await deck.send(files) { self.sending($0) })
        }

        /// The panel is one page and never goes anywhere else.
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            navigationAction.request.url?.scheme == "about" ? .allow : .cancel
        }

        /// If iPadOS closed the page to free memory, show it again.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            if let shown { view?.show(shown) }
        }
    }
}
