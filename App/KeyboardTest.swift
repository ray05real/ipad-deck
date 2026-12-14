#if DEBUG
import SwiftUI

/// A stand-in for the panel, only in test builds (never in the app that's published): it shows what would be typed on
/// the PC, so the keyboard can be tried on a simulated iPad and iPhone without a PC.
struct KeyboardTestView: View {
    @StateObject private var deck = DeckClient()

    var body: some View {
        ZStack {
            Color.deckBackground.ignoresSafeArea()
            PanelView(html: Self.page, deck: deck).ignoresSafeArea()
        }
    }

    private static let page = #"""
    <!doctype html><meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
    <style>body{background:#0b0d12;color:#fff;font:17px -apple-system;margin:0;padding:80px 16px}button,input{font:inherit;padding:10px 14px;margin:4px}
    #edge{position:fixed;left:0;right:0;height:3px;background:#22c55e;bottom:0}</style>
    <button id="open">Open</button><button id="middle">Middle</button><button id="plain">Plain</button><button id="bar">Suggest</button>
    <button id="close">Shut</button><button id="other">Nothing</button>
    <input id="web" placeholder="web box">
    <p id="pc">PC:</p><p id="log">LOG:</p><div id="edge"></div>
    <script>
    const $ = (i) => document.getElementById(i), tell = (m) => webkit.messageHandlers.deck.postMessage(m);
    let pc = '', before = '', round = null, log = [];
    const show = () => { $('pc').textContent = 'PC:' + pc.replaceAll('\n', '⏎') + '|'; $('log').textContent = 'LOG:' + log.slice(-14).join(' '); };
    $('open').onclick = () => tell({ keyboard: 'open', autocorrect: true, capitals: true, suggestions: false, start: '' });
    $('middle').onclick = () => tell({ keyboard: 'open', autocorrect: true, capitals: true, suggestions: false, start: ', ' });
    $('plain').onclick = () => tell({ keyboard: 'open', autocorrect: false, capitals: false, suggestions: false, start: '' });
    $('bar').onclick = () => tell({ keyboard: 'open', autocorrect: true, capitals: true, suggestions: true, start: '' });
    $('close').onclick = () => tell({ keyboard: 'close' });
    $('other').onclick = () => { pc = ''; log = []; show(); };
    window.deckKeyboard = (e) => {
      if (e.text !== undefined) {
        if (e.round !== round) { round = e.round; before = e.start; }
        let same = 0;
        while (same < e.text.length && same < before.length && e.text[same] === before[same]) same++;
        const gone = before.length - same;
        pc = pc.slice(0, pc.length - gone) + e.text.slice(same);
        before = e.text;
      } else if (e.key) { log.push(e.key); if (e.key === 'backspace') pc = pc.slice(0, -1); }
      else if (e.open !== undefined) { log.push((e.open ? 'open' : 'closed') + Math.round(e.covers)); $('edge').style.bottom = e.covers + 'px'; }
      show();
    };
    show();
    </script>
    """#
}
#endif
