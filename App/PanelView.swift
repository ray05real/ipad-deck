import SwiftUI
import UIKit
import WebKit

/// Shows the panel that came from the PC. The panel can't reach the network itself: it can only ask this app to pass
/// things on to the PC, which goes through the encrypted connection.
struct PanelView: UIViewRepresentable {
    let html: String
    let deck: DeckClient

    func makeCoordinator() -> Coordinator { Coordinator(deck: deck) }

    func makeUIView(context: Context) -> WKWebView {
        let settings = WKWebViewConfiguration()
        settings.websiteDataStore = .nonPersistent()
        settings.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "deck")
        let web = WKWebView(frame: .zero, configuration: settings)
        web.navigationDelegate = context.coordinator
        web.isOpaque = false
        web.backgroundColor = UIColor(Color.deckBackground)
        web.scrollView.backgroundColor = UIColor(Color.deckBackground)
        web.scrollView.isScrollEnabled = false
        web.scrollView.bounces = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.allowsLinkPreview = false
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        guard context.coordinator.shown != html else { return }
        context.coordinator.shown = html
        web.loadHTMLString(html, baseURL: nil)
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
        let deck: DeckClient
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

        /// The panel is one page and never goes anywhere else.
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            navigationAction.request.url?.scheme == "about" ? .allow : .cancel
        }

        /// If iPadOS closed the page to free memory, show it again.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            if let shown { webView.loadHTMLString(shown, baseURL: nil) }
        }
    }
}
