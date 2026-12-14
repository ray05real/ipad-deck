"""A pretend PC for trying the Android app on a simulated phone: the same handshake and encryption as a real one, and a
small page in place of the panel. It writes down everything that arrives."""
import base64, hashlib, hmac, json, secrets
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from cryptography.hazmat.primitives.ciphers.aead import AESGCM

PAGE = """<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval'; style-src 'unsafe-inline'; img-src blob: data:">
</head><body style="background:#123;color:#fff;font:20px sans-serif"><h1>Panel is here</h1><p id=said></p><input id=own placeholder="own box" style="position:fixed;bottom:8px;left:8px;font-size:20px"><script>
const ask = (m) => webkit.messageHandlers.deck.postMessage(m);
const pc = (path, body) => ask({path, body: JSON.stringify(body)});
window.deckKeyboard = (e) => { said.textContent = JSON.stringify(e); pc('event', e); };
window.todo = {};
(async () => {
  await pc('event', {app: window.deckApp, size: [innerWidth, innerHeight], turn: await ask({turn: ''})});
  for (;;) {
    let next; try { next = JSON.parse(await pc('next', {})); } catch { next = {}; }
    if (next.do) { let r; try { r = await ask(next.do); } catch (e) { r = String(e); } pc('event', {did: next.do, answer: r}); }
    if (next.tap) document.getElementById('own').focus();
    if (next.ask) pc('event', {value: String(eval(next.ask))});
    await new Promise((go) => setTimeout(go, 200));
  }
})();
</script></body></html>"""

code, secret = secrets.token_hex(8), secrets.token_bytes(32)
devices, sessions, events, queue, files = {}, {}, [], [], {}
copied = {}  # what's "on the clipboard" of this PC: {"text": ...} or {"files": {name: data}}


def b64(data): return base64.urlsafe_b64encode(data).rstrip(b"=").decode()
def unb64(text): return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))
def derive(key, *parts): return hmac.new(key, "\n".join(parts).encode(), hashlib.sha256).digest()
def link(host, port): return f"ipaddeck://pair?h=192.0.2.1,{host}&p={port}&c={code}&s={b64(secret)}&n=TEST-PC"


class PC(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass

    def do_POST(self):
        raw = self.rfile.read(int(self.headers["Content-Length"]))
        path = self.path.removeprefix("/api/")
        try: status, body = 200, self.reply(path, raw)
        except PermissionError: status, body = 401, b"{}"
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def reply(self, path, raw):
        if path == "pair":
            told = json.loads(raw)
            if told["code"] != code: raise PermissionError
            box = unb64(told["box"])
            about = json.loads(AESGCM(derive(secret, "deck pair")).decrypt(box[:12], box[12:], f"pair\n{code}".encode()))
            key = unb64(about["key"])
            assert len(key) == 32 and 16 <= len(about["device"]) <= 64
            devices[about["device"]] = key
            events.append({"paired": about["name"]})
            nonce = secrets.token_bytes(12)
            return json.dumps({"box": b64(nonce + AESGCM(derive(key, "deck paired")).encrypt(nonce, b'{"ok": true, "pc": "TEST-PC"}', b"paired"))}).encode()
        if path == "hello":
            told = json.loads(raw)
            key = devices.get(told["device"])
            if key is None: raise PermissionError
            about = (told["device"], told["nonce"], secrets.token_hex(16), secrets.token_hex(16))
            sessions[about[3]] = {"in": derive(key, "deck to pc", *about), "out": derive(key, "deck to device", *about), "used": set()}
            return json.dumps({"session": about[3], "nonce": about[2], "pc": "TEST-PC", "proof": derive(key, "deck pc proof", *about, "TEST-PC").hex()}).encode()
        session, count = sessions.get(self.headers["X-Deck-Session"]), int(self.headers["X-Deck-Count"])
        if session is None or count in session["used"]: raise PermissionError
        session["used"].add(count)
        nonce = count.to_bytes(12, "big")
        body = AESGCM(session["in"]).decrypt(nonce, raw, f"request\n{path}".encode())
        if path != "filepart": body = json.loads(body)
        answer = {"ok": True, "panel": "1"}
        if path == "panel": answer["html"] = PAGE
        elif path == "next": answer = queue.pop(0) if queue else {}
        elif path == "event": events.append(body)
        elif path == "paste": events.append({"paste": {k: v if k != "image" else base64.b64decode(v) for k, v in body.items()}})
        elif path == "filestart":
            number = secrets.token_hex(16)
            files[number] = {**body, "data": bytearray()}
            answer = {"ok": True, "id": number, "piece": 4 << 20}
        elif path == "filepart":
            file, place = files[body[:16].hex()], int.from_bytes(body[16:24], "big")
            if place == len(file["data"]): file["data"] += body[24:]
            answer = {"ok": place + len(body) - 24 <= len(file["data"]), "have": len(file["data"])}
        elif path == "files":
            events.append({"files": [files[n] for n in body["ids"]]})
            answer = {"ok": True, "files": len(body["ids"]), "blocked": None}
        elif path == "copied":
            answer = {"ok": True, "text": copied["text"]} if "text" in copied else {"ok": True, "files": [{"id": n, "name": n, "size": len(d)} for n, d in copied["files"].items()]}
        elif path == "copiedpart":
            return AESGCM(session["out"]).encrypt(nonce, b"\1" + copied["files"][body["id"]][body["at"]:body["at"] + (4 << 20)], f"reply\n{path}".encode())
        elif path == "filestop": events.append({"stopped": body["ids"]})
        return AESGCM(session["out"]).encrypt(nonce, json.dumps(answer).encode(), f"reply\n{path}".encode())


def start(port=8765):
    import threading
    server = ThreadingHTTPServer(("127.0.0.1", port), PC)  # the simulated phone reaches it as 10.0.2.2
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server
