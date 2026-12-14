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
    <button id="side">Side</button><button id="up">Up</button><button id="free">Free</button><button id="paste">Clip</button>
    <button id="close">Shut</button><button id="other">Nothing</button><button id="save">Keep</button>
    <input id="web" placeholder="web box">
    <p id="pc">PC:</p><p id="log">LOG:</p><div id="edge"></div>
    <script>
    const $ = (i) => document.getElementById(i), tell = (m) => webkit.messageHandlers.deck.postMessage(m);
    let pc = '', at = 0, before = '', round = null, log = [];  // "at" is where the PC's text cursor is
    const show = () => { $('pc').textContent = 'PC:' + (pc.slice(0, at) + '|' + pc.slice(at)).replaceAll('\n', '⏎'); $('log').textContent = 'LOG:' + log.slice(-14).join(' '); };
    $('open').onclick = () => tell({ keyboard: 'open', autocorrect: true, capitals: true, suggestions: false, start: '' });
    $('middle').onclick = () => tell({ keyboard: 'open', autocorrect: true, capitals: true, suggestions: false, start: ', ' });
    $('plain').onclick = () => tell({ keyboard: 'open', autocorrect: false, capitals: false, suggestions: false, start: '' });
    $('bar').onclick = () => tell({ keyboard: 'open', autocorrect: true, capitals: true, suggestions: true, start: '' });
    $('paste').onclick = async () => {
      const r = JSON.parse(await tell({ paste: 'test' }));
      if (r.image) {
        const zipped = new Blob([Uint8Array.from(atob(r.image), (c) => c.charCodeAt(0))]).stream().pipeThrough(new DecompressionStream('deflate-raw'));
        const px = new Uint8Array(await new Response(zipped).arrayBuffer()), last = px.length - 4;
        log.push(`picture:${r.width}x${r.height}:${px.length}:top=${[...px.slice(0, 3)]}:bottom=${[...px.slice(last, last + 3)]}`);
      } else log.push('clip:' + (r.text || r.error));
      show();
    };
    const turn = (way) => () => tell({ turn: way }).then((now) => { log.push('turn:' + now + ':' + (window.deckApp.turn || 0)); show(); });
    $('side').onclick = turn('right'); $('up').onclick = turn('up'); $('free').onclick = turn('auto');
    $('save').onclick = async () => { const r = JSON.parse(await tell({ saveTest: 1 })); log.push('save:' + (r.said || r.error || JSON.stringify(r))); show(); };
    $('close').onclick = () => tell({ keyboard: 'close' });
    $('other').onclick = () => { pc = ''; at = 0; log = []; show(); };
    window.deckKeyboard = (e) => {
      if (e.text !== undefined) {
        if (e.round !== round) { round = e.round; before = e.start; }
        let same = 0;
        while (same < e.text.length && same < before.length && e.text[same] === before[same]) same++;
        const gone = before.length - same;
        const added = e.text.slice(same);
        pc = pc.slice(0, Math.max(0, at - gone)) + added + pc.slice(at);
        at = Math.max(0, at - gone) + added.length;
        before = e.text;
      } else if (e.key) { log.push(e.key); if (e.key === 'backspace' && at) { pc = pc.slice(0, at - 1) + pc.slice(at); at--; } }
      else if (e.arrows) { at = Math.max(0, Math.min(pc.length, at + (e.arrows.x || 0))); log.push(e.arrows.end ? 'end' : 'arrows' + (e.arrows.x || 0) + ',' + (e.arrows.y || 0)); }
      else if (e.open !== undefined) { log.push((e.open ? 'open' : 'closed') + Math.round(e.covers)); $('edge').style.bottom = e.covers + 'px'; }
      show();
    };
    show();
    </script>
    """#
}
#endif
