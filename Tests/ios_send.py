"""Connects the app on the simulator to a pretend PC (android/test/fake_pc.py) and has it send files. ios_send.py <simulator>"""
import hashlib, json, os, subprocess, sys, time
from unicodedata import normalize

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "android", "test"))
import fake_pc
from fake_pc import events, queue

APP, failed = "com.ray05real.ipaddeck", []


def check(what, good, seen=""):
    print("DECK", "ok  " if good else "FAIL", what, "" if good else f"-> {str(seen)[:600]}", flush=True)
    if not good: failed.append(what)
def wait(test, seconds):
    end = time.time() + seconds
    while time.time() < end:
        for e in list(events):
            if test(e): return e
        time.sleep(0.2)


fake_pc.start()
subprocess.run(["xcrun", "simctl", "privacy", sys.argv[1], "grant", "photos-add", APP])  # before it starts: iOS closes an app when this changes
subprocess.run(["xcrun", "simctl", "launch", "--terminate-running-process", sys.argv[1], APP, "-pair", fake_pc.link("127.0.0.1", 8765)], check=True)
check("connects", wait(lambda e: "paired" in e, 240), events)
start = wait(lambda e: "app" in e, 90)
check("the panel knows it can send files", start and start["app"].get("files") == 1, start)
for size in (60_000_000, 3):
    queue.append({"do": {"sendTest": size}})
    got = wait(lambda e: "files" in e and e["files"][0]["size"] == size, 120)
    answer = wait(lambda e: e.get("did", {}).get("sendTest") == size, 30)
    file = got and got["files"][0]
    check(f"a video of {size:,} bytes arrives, with its name", file and file["name"] == "Made up.mov", file and file["name"])
    want = bytearray(size)
    want[::97] = bytes(i & 255 for i in range(len(range(0, size, 97))))
    check("exactly the same, byte for byte", file and file["data"] == want, file and len(file["data"]))
    check("and the panel is told", answer and '"ok":true' in answer["answer"].replace(" ", "") and '"isFile":true' in answer["answer"].replace(" ", ""), answer)
def ask(what, seconds=90):
    before = len(events)
    queue.append({"do": what})
    end = time.time() + seconds
    while time.time() < end:
        for e in events[before:]:
            if e.get("did") == what: return json.loads(normalize("NFC", e["answer"] or "{}"))
        time.sleep(0.2)
    print("DECK no answer to", what, flush=True)
    return {}


if not ask({"gotTest": 1}, 40): sys.exit("DECK FAIL Deck doesn't answer anymore")
fake_pc.copied.update(text="Ciao 🎉 from the PC")
r = ask({"fetch": True}, 40)
if not r: sys.exit("DECK FAIL no answer about the text")
check("a text copied on the PC arrives", r.get("ok") and "text" in r and ask({"gotTest": 1}).get("text") == "Ciao 🎉 from the PC", r)
subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)), "make_screenshot.py"), "picture.png"], check=True)
wanted = {"Invoice è.pdf": b"%PDF-1.4" + os.urandom(9_000_000), "Photo.png": open("picture.png", "rb").read(), "empty.txt": b"", "no ending": b"abc"}
fake_pc.copied.clear()
fake_pc.copied["files"] = wanted
for again in (False, True):
    r = ask({"fetch": True})
    check("four files arrive", r.get("ok") and r.get("files") == list(wanted) and r.get("clipboard") is True, r)
    t = ask({"gotTest": 1})
    check("exactly the same, byte for byte", t.get("sums") == [hashlib.sha256(d).hexdigest() for d in wanted.values()], t)
    check("and are on the clipboard", "com.adobe.pdf" in t.get("clipboard", []), t)
    r = ask({"got": "save"})
    check("the photo is saved in Photos, the rest in the folder", r.get("ok") and "Saved to your photos." in r.get("said", "") and "3 files are in Files" in r.get("said", ""), r)
    t = ask({"gotTest": 1})
    check("the folder has the right files" + (", and nothing was replaced" if again else ""), t.get("folder") == sorted(["Invoice è.pdf", "empty.txt", "no ending"] + (["Invoice è 2.pdf", "empty 2.txt", "no ending 2"] if again else [])), t)
big = os.urandom(1 << 20) * 170
fake_pc.copied["files"] = {"Long video.mp4": big}
r = ask({"fetch": True}, 180)
check("a 178 MB video arrives, but isn't put on the clipboard", r.get("ok") and r.get("clipboard") is False, r)
check("exactly the same, too", ask({"gotTest": 1}).get("sums") == [hashlib.sha256(big).hexdigest()])
r = ask({"got": "save"})
check("a video that Photos can't open goes to the folder", r.get("ok") and "Long video.mp4" in r.get("said", "") and "can’t open" in r.get("said", ""), r)

fake_pc.sessions.clear()
queue.append({"do": {"sendTest": 9_000_000}})
check("also right after the PC was restarted", wait(lambda e: "files" in e and e["files"][0]["size"] == 9_000_000, 90), [list(e) for e in events[-3:]])
print("DECK", "ALL GOOD" if not failed else f"{len(failed)} FAILED", flush=True)
sys.exit(bool(failed))
