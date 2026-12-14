"""Installs the app on the simulated phone, connects it to the pretend PC and tries what matters."""
import hashlib, json, os, re, subprocess, sys, time, zlib

import fake_pc
from fake_pc import events, queue

apk, pictures = sys.argv[1:3]
os.makedirs(pictures, exist_ok=True)
failed = []


def adb(*args, **more): return subprocess.run(["adb", *args], capture_output=True, text=True, timeout=120, **more).stdout
def shell(*args): return adb("shell", *args)
def picture(name):
    with open(f"{pictures}/{name}.png", "wb") as f: subprocess.run(["adb", "exec-out", "screencap", "-p"], stdout=f)
def check(what, good, seen=""):
    print("ok  " if good else "FAIL", what, "" if good else f"-> {seen}", flush=True)
    if not good: failed.append(what)
def wait(test, seconds=15):
    end = time.time() + seconds
    while time.time() < end:
        for e in list(events):
            if test(e): return e
        time.sleep(0.2)
def tap(words, seconds=15):
    """Tap what has these words on it."""
    end = time.time() + seconds
    while time.time() < end:
        shell("uiautomator", "dump", "/sdcard/ui.xml")
        found = re.search(r'(?:text|content-desc)="' + words + r'"[^>]*?bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', shell("cat", "/sdcard/ui.xml"), re.I)
        if found:
            l, t, r, b = map(int, found.groups())
            shell("input", "tap", str((l + r) // 2), str((t + b) // 2))
            return True
        time.sleep(0.5)
    return False


fake_pc.start()
print(adb("install", "-r", apk))
adb("logcat", "-c")
shell("settings", "put", "secure", "immersive_mode_confirmations", "confirmed")  # Android's own "Viewing full screen", shown once
shell("am", "start", "-W", "-n", "com.ray05real.deck/.MainActivity")
time.sleep(3)
picture("1 connect")
shell("am", "start", "-a", "android.intent.action.VIEW", "-d", "'" + fake_pc.link("10.0.2.2", 8765) + "'", "com.ray05real.deck")
check("asks before connecting to a scanned link", tap("Connect"))
check("is added to the PC", wait(lambda e: "paired" in e, 30))
start = wait(lambda e: "app" in e, 30)
check("shows the panel", start, events)
check("the panel knows what this app can do", start and start["app"].get("keyboard") and start["app"].get("paste"), start)
time.sleep(1)
picture("2 panel")

queue.append({"do": {"keyboard": "open", "start": "", "autocorrect": True}})
opened = wait(lambda e: e.get("open") is True)
check("the keyboard opens, and the panel knows how high it is", opened and opened["covers"] > 100, opened)
time.sleep(1)
picture("3 keyboard")
shell("input", "text", "hello")
check("typing arrives", wait(lambda e: e.get("text") == "hello"), [e for e in events if "text" in e])
shell("input", "keyevent", "KEYCODE_DEL")
check("deleting arrives", wait(lambda e: e.get("text") == "hell"), [e for e in events if "text" in e][-3:])
shell("input", "keyevent", "KEYCODE_ENTER")
check("Enter arrives", wait(lambda e: e.get("text") == "hell\n"), [e for e in events if "text" in e][-3:])
time.sleep(0.5)
shell("input", "keyevent", "KEYCODE_DEL")
check("deleting with nothing typed here goes to the PC", wait(lambda e: e.get("key") == "backspace"), events[-3:])
shell("input", "keyevent", "KEYCODE_BACK")
check("Back closes the keyboard", wait(lambda e: e.get("open") is False), events[-3:])

queue.append({"tap": True})
time.sleep(1.5)
queue.append({"ask": "document.activeElement.id + ' ' + (window.deckBack ? 1 : 0)"})
check("a text box on the panel itself can be used", wait(lambda e: e.get("value", "").startswith("own")), events[-3:])

queue.append({"do": {"turn": "right"}})
check("the screen can be kept sideways", wait(lambda e: e.get("answer") == "right"), events[-3:])
time.sleep(3)
picture("4 sideways")
queue.append({"ask": "innerWidth > innerHeight"})
check("and turns", wait(lambda e: e.get("value") == "true"), events[-3:])
queue.append({"do": {"turn": "auto"}})
time.sleep(3)

# A picture that looks like a screenshot that was just taken.
shell("pm", "grant", "com.ray05real.deck", "android.permission.READ_MEDIA_IMAGES")
shell("mkdir", "-p", "/sdcard/Pictures/Screenshots")
shell("screencap", "-p", "/sdcard/Pictures/Screenshots/Screenshot_test.png")
shell("am", "broadcast", "-a", "android.intent.action.MEDIA_SCANNER_SCAN_FILE", "-d", "file:///sdcard/Pictures/Screenshots/Screenshot_test.png")
shell("content", "call", "--uri", "content://media", "--method", "scan_volume", "--arg", "external_primary")
time.sleep(4)
queue.append({"do": {"paste": True}})
pasted = wait(lambda e: "paste" in e or "paste" in e.get("did", {}), 30)
got = (pasted or {}).get("paste") or {}
size = len(zlib.decompress(got["image"], -15)) if got.get("image") else 0
check("the newest screenshot is pasted, in the form the PC expects", size and size == got["width"] * got["height"] * 4, {k: v for k, v in got.items() if k != "image"} or pasted)

# Choose a video in Android's own screen for that. It's a made-up one.
made = os.urandom(1 << 20) * 30
with open("made.mp4", "wb") as f: f.write(made)
adb("push", "made.mp4", "/sdcard/Download/Made up.mp4")
shell("content", "call", "--uri", "content://media", "--method", "scan_volume", "--arg", "external_primary")
time.sleep(3)
queue.append({"do": {"pick": "files"}})
time.sleep(3)
picture("4b choose a file")
found = tap("Made up.mp4", 15)
if not found:
    tap("Show roots", 5); tap("Downloads", 10); found = tap("Made up.mp4", 15)
if not wait(lambda e: "files" in e, 5): tap("(?:Select|Open)", 8)
sent = wait(lambda e: "files" in e, 60)
check("a 30 MB video arrives, with its name, exactly the same", sent and sent["files"][0]["name"] == "Made up.mp4" and bytes(sent["files"][0]["data"]) == made, sent and (sent["files"][0]["name"], len(sent["files"][0]["data"])) or found)
check("and the panel is told", wait(lambda e: "pick" in str(e.get("did")) and '"ok":true' in e.get("answer", "")), events[-2:] if not sent else "")

# The other way: what's copied on the PC.
def ask(what, seconds=60):
    before = len(events)
    queue.append({"do": what})
    end = time.time() + seconds
    while time.time() < end:
        for e in events[before:]:
            if e.get("did") == what: return json.loads(e["answer"] or "{}")
        time.sleep(0.2)
    return {}


fake_pc.copied["text"] = "Ciao from the PC"
r = ask({"fetch": True})
check("a text copied on the PC arrives", r.get("ok") and "text" in r, r)
pasted = ask({"paste": True})
check("and is on the clipboard", wait(lambda e: (e.get("paste") or {}).get("text") == "Ciao from the PC", 10), events[-2:])
fake_pc.copied.clear()
wanted = {"Invoice è.pdf": b"%PDF-1.4" + os.urandom(9_000_000), "Photo.png": open(f"{pictures}/1 connect.png", "rb").read(), "empty.txt": b""}
fake_pc.copied["files"] = wanted
r = ask({"fetch": True})
check("three files arrive", r.get("ok") and r.get("files") == list(wanted) and r.get("clipboard") is True, r)
events.append({"mark": 1}); pasted = ask({"paste": True})
back = next((e["files"] for e in reversed(events) if "files" in e), [])
check("pasting them again gives the same files, byte for byte", {f["name"]: bytes(f["data"]) for f in back} == wanted, [(f["name"], len(f["data"])) for f in back] or pasted)
r = ask({"got": "save"})
check("the photo is saved in the gallery, the rest in Downloads", r.get("ok") and "Saved in your gallery." in r.get("said", "") and "2 saved in Downloads" in r.get("said", ""), r)
time.sleep(2)
for path, data in (("/sdcard/Pictures/Deck/Photo.png", wanted["Photo.png"]), ("/sdcard/Download/Deck/Invoice è.pdf", wanted["Invoice è.pdf"])):
    subprocess.run(["adb", "pull", path, "pulled"], capture_output=True)
    check(f"{path.split('/')[-1]} is whole", os.path.exists("pulled") and open("pulled", "rb").read() == data)
    if os.path.exists("pulled"): os.remove("pulled")
queue.append({"do": {"got": "share"}})
time.sleep(4)
picture("4c share")
check("Android's share screen opens", "ResolverActivity" in shell("dumpsys", "activity", "activities") or "ChooserActivity" in shell("dumpsys", "activity", "activities"))
shell("input", "keyevent", "KEYCODE_BACK")
time.sleep(2)

# The PC was restarted: it forgot the conversation, but still knows the phone.
fake_pc.sessions.clear()
queue.append({"ask": "'again'"})
check("connects again by itself after the PC was restarted", wait(lambda e: e.get("value") == "again"), events[-3:])
before = len([e for e in events if "app" in e])
shell("am", "force-stop", "com.ray05real.deck")
shell("am", "start", "-W", "-n", "com.ray05real.deck/.MainActivity")
end = time.time() + 20
while time.time() < end and len([e for e in events if "app" in e]) == before: time.sleep(0.3)
check("still connected after closing the app", len([e for e in events if "app" in e]) > before)
fake_pc.devices.clear(); fake_pc.sessions.clear()
check("says so when the phone was removed on the PC", tap("This phone was removed on your PC. Scan a new code to add it again.", 20))
picture("5 removed")
with open(f"{pictures}/log.txt", "w") as f: f.write(adb("logcat", "-d", "-v", "brief", "*:W"))
crash = adb("logcat", "-d", "-b", "crash")
check("never crashed", "com.ray05real.deck" not in crash, crash[-3000:])
print("ALL GOOD" if not failed else f"{len(failed)} FAILED: {failed}")
sys.exit(bool(failed))
