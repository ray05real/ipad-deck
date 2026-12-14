import SwiftUI
import UIKit

@main
struct DeckApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var deck = DeckClient()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            content
                .environmentObject(deck)
                .preferredColorScheme(.dark)
                .statusBarHidden(true)
                .onAppear { Screenshot.watch() }
                .persistentSystemOverlays(.hidden)
                .task(id: scenePhase) {
                    // A button panel should stay lit while it's on screen.
                    UIApplication.shared.isIdleTimerDisabled = scenePhase == .active
                    if scenePhase == .active { await deck.run() }
                }
        }
    }
}

extension DeckApp {
    @ViewBuilder private var content: some View {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-keyboard-test") { KeyboardTestView() } else { RootView() }
        #else
        RootView()
        #endif
    }
}

struct RootView: View {
    @EnvironmentObject private var deck: DeckClient
    @State private var asked: PairingCode?
    @State private var asking = false
    @State private var problem = ""
    @State private var failed = false

    var body: some View {
        ZStack {
            Color.deckBackground.ignoresSafeArea()
            if deck.pairing == nil || deck.scanning || deck.removed {
                PairView()
            } else if let html = deck.html {
                PanelView(html: html, deck: deck).ignoresSafeArea()
            } else {
                WaitingView()
            }
        }
        #if DEBUG
        .task {  // for ios_send.py
            let words = ProcessInfo.processInfo.arguments
            if let i = words.firstIndex(of: "-pair"), i + 1 < words.count, let code = PairingCode(link: words[i + 1]) { connect(code) }
        }
        #endif
        // The iPad's own camera can open the code, too. Ask first, in case it came from somewhere else.
        .onOpenURL { url in
            guard let code = PairingCode(link: url.absoluteString) else { return }
            asked = code
            asking = true
        }
        .alert("Connect to this PC?", isPresented: $asking, presenting: asked) { code in
            Button("Connect") { connect(code) }
            Button("Cancel", role: .cancel) {}
        } message: { code in
            Text("\(code.pc). Only do this if you just scanned the code on your own PC’s screen.")
        }
        .alert("Couldn’t connect", isPresented: $failed) {
            Button("OK") {}
        } message: {
            Text(problem)
        }
    }

    private func connect(_ code: PairingCode) {
        Task {
            if let message = await deck.pair(code) {
                problem = message
                failed = true
            }
        }
    }
}

private struct WaitingView: View {
    @EnvironmentObject private var deck: DeckClient

    var body: some View {
        VStack(spacing: 14) {
            switch deck.status {
            case .offline:
                Text("Can’t reach your PC").font(.title2.bold())
                Text("Make sure your PC is on and on the same Wi-Fi as this device. This screen connects by itself.")
                    .foregroundStyle(Color.deckMuted)
                Button("Scan a new code") { deck.scanning = true }.buttonStyle(.bordered).padding(.top, 6)
            case .searching:
                ProgressView().controlSize(.large)
                Text("Looking for your PC on the Wi-Fi…").foregroundStyle(Color.deckMuted)
            case .connecting, .online:
                ProgressView().controlSize(.large)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 440)
        .padding(28)
    }
}

extension Color {
    static let deckBackground = Color(red: 0.043, green: 0.051, blue: 0.071)
    static let deckPanelLight = Color(red: 0.133, green: 0.157, blue: 0.212)
    static let deckMuted = Color(red: 0.545, green: 0.576, blue: 0.655)
}
