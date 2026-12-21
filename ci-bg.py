"""Background mode on a real Mac: click a chat box in Chrome, type, press Return, and see whether the page sent it;
then scroll a long page and see whether the page moved.

Chrome stands in for Slack and other web-based apps. The page reports to this script, so "sent" is what the page did,
not what Freefall thinks it did. No key, no model, nothing from outside this machine.
"""
import http.server
import json
import re
import subprocess
import sys
import threading
import time

CLIENT = "app/.build/debug/freefall-client"
got = []
KINDS = {
    "editable": '<div id=b contenteditable style="height:60px;border:2px solid #888;font-size:20px"></div>',
    "textarea": '<textarea id=b style="width:100%;height:60px;font-size:20px"></textarea>',
}
PAGE = """<!doctype html><title>Chat %s</title><body style="margin:0;font-family:sans-serif"><h1>Chat</h1>
<div style="position:fixed;left:20px;right:20px;top:200px">%s</div><script>
const b=document.getElementById('b'), say=(k,v)=>fetch('/'+k,{method:'POST',body:JSON.stringify(v)});
b.onfocus=()=>say('focus',1); b.oninput=()=>say('input',b.value??b.innerText);
b.onkeydown=e=>{say('key',e.key); if(e.key==='Enter'){e.preventDefault(); say('sent',b.value??b.innerText); if('value' in b)b.value='';else b.innerText=''}};
say('ready',[screenX,screenY,outerHeight-innerHeight,innerWidth]);</script>"""


SCROLL_PAGE = """<!doctype html><title>Long page</title><body style="margin:0;font-family:sans-serif"><h1>Long page</h1>
<div style="height:6000px;background:linear-gradient(#fff,#88f)"></div><script>
const say=(k,v)=>fetch('/'+k,{method:'POST',body:JSON.stringify(v)}); addEventListener('scroll',()=>say('scrolled',scrollY));
say('ready',[screenX,screenY,outerHeight-innerHeight,innerWidth]);</script>"""

# One colour edge to edge, so a probe of the page can tell it from anything that covers it.
GREEN_PAGE = """<!doctype html><title>Green page</title><body style="margin:0;background:#00b050"><script>
fetch('/ready',{method:'POST',body:JSON.stringify([screenX,screenY,outerHeight-innerHeight,innerWidth])});</script>"""


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        kind = self.path.strip("/")
        pages = {"scroll": SCROLL_PAGE, "green": GREEN_PAGE}
        body = (PAGE % (kind, KINDS[kind])).encode() if kind in KINDS else pages.get(kind, "").encode()
        self.send_response(200 if body else 404)
        self.send_header("content-type", "text/html; charset=utf-8")
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        got.append((self.path[1:], json.loads(self.rfile.read(int(self.headers["content-length"])))))
        self.send_response(204)
        self.end_headers()

    def log_message(self, *a):
        pass


def run(*a, timeout=30):
    with open("/tmp/bg.out", "w+") as f:  # a file, not a pipe: a grandchild that keeps a pipe open would block us
        p = subprocess.Popen(a, stdout=f, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
        try:
            p.wait(timeout)
        except subprocess.TimeoutExpired:
            p.kill()
            return f"TIMEOUT after {timeout} s: {a[0]} {a[1] if len(a) > 1 else ''}"
        f.seek(0)
        return f.read().strip()


def wait(kind, seconds):
    end = time.time() + seconds
    while time.time() < end:
        for k, v in list(got):
            if k == kind:
                return v
        time.sleep(0.1)


srv = http.server.ThreadingHTTPServer(("127.0.0.1", 8899), H)
threading.Thread(target=srv.serve_forever, daemon=True).start()
print(run(CLIENT, "doctor"), flush=True)
failed = 0
for kind in KINDS:
    for front in (False, True):
        got.clear()
        run("pkill", "-x", "Google Chrome")
        time.sleep(1.5)
        print("opening Chrome:", kind, "front" if front else "behind", flush=True)
        app = subprocess.Popen(
            ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", f"--user-data-dir=/tmp/chrome-{kind}-{front}",
             "--no-first-run", "--no-default-browser-check", "--disable-sync", "--use-mock-keychain", "--password-store=basic",
             "--window-position=80,60", "--window-size=800,560", f"--app=http://127.0.0.1:8899/{kind}"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL, start_new_session=True)
        ready = wait("ready", 40)
        if not ready:
            print(kind, "front" if front else "behind", "page never opened; Chrome exit code:", app.poll(), flush=True)
            run("screencapture", "-x", f"shots-bg/{kind}-never-opened.png", timeout=10)
            failed += 1
            continue
        time.sleep(2)
        bring = f'tell application "System Events" to set frontmost of first process whose unix id is {app.pid} to true'
        print("front:", run("osascript", "-e", bring, timeout=15) if front else run("open", "-a", "TextEdit", timeout=20), flush=True)
        time.sleep(2)
        x, y, bar, width = ready
        gx, gy = x + width / 2, y + bar + 230
        frame = run(CLIENT, "hit", "--app", "Google Chrome", "100", "100")
        m = re.search(r"global \D*([\d.]+)\D+([\d.]+)", frame)
        k = 100 / float(m.group(1)) if m else 1.0
        got.clear()
        text = f"hello from {kind}"
        # Behind: as in a Background task on an app it works in behind the user's windows, the frame shows Chrome
        # alone, so the click is aimed at Chrome (--shown-app), not at the window that covers the spot.
        view = [] if front else ["--shown-app", "Google Chrome"]
        out = run(CLIENT, "act", "--mode", "background", *view, f"click {gx * k:.0f} {gy * k:.0f}", f'type "{text}"',
                  "press return")
        sent = wait("sent", 3)
        ok = sent is not None and text in str(sent)
        failed += not ok
        print(f"\n=== {kind}, Chrome {'in front' if front else 'behind TextEdit'}: {'SENT' if ok else 'NOT SENT'} {sent!r}")
        print(out)
        print("page saw:", got[-12:])
        run("screencapture", "-x", f"shots-bg/{kind}-{'front' if front else 'behind'}.png", timeout=10)
print(f"\nBACKGROUND: {4 - failed}/4 sent")

# Scrolling: the page reports its own scrollY, so "moved" is what the page did, not what Freefall reported.
moved = 0
for front in (False, True):
    got.clear()
    run("pkill", "-x", "Google Chrome")
    time.sleep(1.5)
    app = subprocess.Popen(
        ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", f"--user-data-dir=/tmp/chrome-scroll-{front}",
         "--no-first-run", "--no-default-browser-check", "--disable-sync", "--use-mock-keychain", "--password-store=basic",
         "--window-position=80,60", "--window-size=800,560", "--app=http://127.0.0.1:8899/scroll"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL, start_new_session=True)
    ready = wait("ready", 40)
    if not ready:
        print("scroll page never opened", flush=True)
        continue
    time.sleep(2)
    bring = f'tell application "System Events" to set frontmost of first process whose unix id is {app.pid} to true'
    print("front:", run("osascript", "-e", bring, timeout=15) if front else run("open", "-a", "TextEdit", timeout=20), flush=True)
    time.sleep(2)
    x, y, bar, width = ready
    gx, gy = x + width / 2, y + bar + 250
    frame = run(CLIENT, "hit", "--app", "Google Chrome", "100", "100")
    m = re.search(r"global \D*([\d.]+)\D+([\d.]+)", frame)
    k = 100 / float(m.group(1)) if m else 1.0
    got.clear()
    # As in a real Background task: input goes to the app worked in (named here; `open` would add a window).
    out = run(CLIENT, "act", "--mode", "background", "--target-app", "Google Chrome", f"scroll {gx * k:.0f} {gy * k:.0f} 0 400")
    time.sleep(1.5)  # a pixel scroll arrives as one event: let the page settle, then take its last position
    y_after = next((v for k2, v in reversed(got) if k2 == "scrolled"), None)
    ok = y_after is not None and float(y_after) >= 200  # asked for 400 px: it must move most of it, not a few px
    moved += ok
    print(f"\n=== scroll, Chrome {'in front' if front else 'behind TextEdit'}: {'MOVED' if ok else 'DID NOT MOVE'} scrollY={y_after!r}")
    print(out)
    run("screencapture", "-x", f"shots-bg/scroll-{'front' if front else 'behind'}.png", timeout=10)
print(f"\nBACKGROUND SCROLL: {moved}/2 moved")

# Background view: Chrome (a green page) covered by a TextEdit window. The whole display shows TextEdit at the probe;
# Background's view of the app worked in shows Chrome alone, at its place, so the probe must be green there.
got.clear()
run("pkill", "-x", "Google Chrome")
time.sleep(1.5)
app = subprocess.Popen(
    ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "--user-data-dir=/tmp/chrome-view",
     "--no-first-run", "--no-default-browser-check", "--disable-sync", "--use-mock-keychain", "--password-store=basic",
     "--window-position=80,60", "--window-size=800,560", "--app=http://127.0.0.1:8899/green"],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL, start_new_session=True)
ready = wait("ready", 40)
view_ok = False
if not ready:
    print("green page never opened", flush=True)
else:
    time.sleep(2)
    cover = (
        'tell application "TextEdit"\nactivate\nmake new document\n'
        "set bounds of front window to {40, 40, 940, 700}\nend tell"
    )
    print("cover:", run("osascript", "-e", cover, timeout=10), flush=True)
    time.sleep(2)
    x, y, bar, width = ready
    probe = f"{x + 200},{y + bar + 150},200,150"  # inside the page, under the TextEdit window
    out = run(CLIENT, "viewcheck", "--app", "Google Chrome", "--probe", probe, "--out", "shots-bg", timeout=60)
    print(out)

    def rgb(label):
        m = re.search(label + r": .*probe rgb=(\d+),(\d+),(\d+)", out)
        return tuple(map(int, m.groups())) if m else None

    def green(c):
        return c is not None and c[1] > 140 and c[0] < 90 and c[2] < 130

    whole, alone = rgb("WHOLE"), rgb("ALONE")
    view_ok = green(alone)
    print(f"\n=== view: whole display at the probe {whole} ({'covered' if whole and not green(whole) else 'NOT covered'}), "
          f"app alone {alone} ({'the page' if view_ok else 'NOT the page'})")
    run("screencapture", "-x", "shots-bg/view-screen.png", timeout=10)
print(f"\nBACKGROUND VIEW: {'shows the covered app' if view_ok else 'FAILED'}")
run("pkill", "-x", "Google Chrome")
run("pkill", "-x", "TextEdit")  # nothing of these checks left running for the packaging steps after them
run("pkill", "-x", "osascript")
import os

sys.stdout.flush()
os._exit(0)
