"""Connects the app on the simulator to a pretend PC (android/test/fake_pc.py) and has it send files. ios_send.py <simulator>"""
import os, subprocess, sys, time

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
fake_pc.sessions.clear()
queue.append({"do": {"sendTest": 9_000_000}})
check("also right after the PC was restarted", wait(lambda e: "files" in e and e["files"][0]["size"] == 9_000_000, 90), [list(e) for e in events[-3:]])
print("DECK", "ALL GOOD" if not failed else f"{len(failed)} FAILED", flush=True)
sys.exit(bool(failed))
