"""Freefall's own Background mode against a chat app in real Chrome: pick a person, type, send. The page says what it got."""
import http.server, json, os, re, subprocess, sys, threading, time
from pathlib import Path

CLIENT = "app/.build/debug/freefall-client"
got = []
NAMES = ["Asha", "Bruno", "Erika", "Farah", "Goran"]
PAGE = """<!doctype html><title>Chat</title><style>body{margin:0;font:16px sans-serif}.r{height:30px;line-height:30px;padding:0 12px;cursor:pointer}</style>
<div style="position:fixed;left:0;top:0;width:200px">%s</div>
<div style="position:fixed;left:220px;right:20px;top:20px" id=who>nobody</div>
<div id=b contenteditable role=textbox aria-label="Message" style="position:fixed;left:220px;right:90px;top:300px;height:60px;border:2px solid #888"></div>
<button id=s style="position:fixed;right:20px;top:300px">Send</button><script>
const b=document.getElementById('b'), say=(k,v)=>fetch('/'+k,{method:'POST',body:JSON.stringify(v)});
document.querySelectorAll('.r').forEach(r=>r.onclick=()=>{who.textContent=r.textContent; say('picked',r.textContent)});
const send=()=>{say('SENT',who.textContent+': '+b.innerText); b.innerText=''}; s.onclick=send; b.oninput=()=>say('input',b.innerText);
b.onkeydown=e=>{if(e.key==='Enter'){e.preventDefault();send()}}; say('ready',[screenX,screenY,outerHeight-innerHeight,innerWidth]);</script>""" % "".join(
    f'<div class=r {"role=treeitem tabindex=-1" if i % 2 else ""}>{n}</div>' for i, n in enumerate(NAMES))


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.send_header("content-type", "text/html"); self.end_headers(); self.wfile.write(PAGE.encode())

    def do_POST(self):
        got.append((self.path[1:], json.loads(self.rfile.read(int(self.headers["content-length"])) or b"0")))
        self.send_response(204); self.end_headers()

    def log_message(self, *a): pass


def run(*a, timeout=60):
    with open("/tmp/o", "w+") as f:
        p = subprocess.Popen(a, stdout=f, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
        try: p.wait(timeout)
        except subprocess.TimeoutExpired: p.kill(); return "TIMEOUT " + " ".join(a[:2])
        f.seek(0); return f.read().strip()


threading.Thread(target=http.server.ThreadingHTTPServer(("127.0.0.1", 8899), H).serve_forever, daemon=True).start()
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
ELECTRON = os.path.abspath("el/node_modules/electron/dist/Electron.app/Contents/MacOS/Electron")
APPS = {"Electron": ("Electron", lambda tag: [ELECTRON, "http://127.0.0.1:8899/"]),
        "Chrome": ("Google Chrome", lambda tag: [CHROME, f"--user-data-dir=/tmp/c-{tag}", "--no-first-run", "--no-default-browser-check", "--disable-sync",
                                                  "--use-mock-keychain", "--window-position=80,60", "--window-size=800,560", "--app=http://127.0.0.1:8899/"])}


def start(which, tag):
    got.clear(); run("pkill", "-x", APPS[which][0]); time.sleep(1)
    app = subprocess.Popen(APPS[which][1](tag), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    end = time.time() + 60
    while time.time() < end and not any(k == "ready" for k, _ in got): time.sleep(0.2)
    return app, next((v for k, v in got if k == "ready"), None)


score = total = 0
for which, where in (("Electron", "front"), ("Electron", "behind"), ("Chrome", "front"), ("Chrome", "behind")):
    NAME = APPS[which][0]
    for how in ("pixels", "elements"):
        total += 1
        app, ready = start(which, f"{where}-{how}")
        print(f"\n===== {which} {where}, by {how}: ready {ready}", flush=True)
        if not ready: continue
        time.sleep(2)
        user = None
        if where == "behind":
            run("pkill", "-x", "TextEdit"); Path("/tmp/mine.txt").write_text(""); run("open", "-a", "TextEdit", "/tmp/mine.txt", timeout=20); time.sleep(2)
            # the user types in their own app the whole time
            user = subprocess.Popen(["osascript", "-e", 'tell application "System Events"', "-e", "repeat 40 times", "-e", 'keystroke "u"', "-e", "delay 0.08", "-e", "end repeat", "-e", "end tell"])
        else: run("osascript", "-e", f'tell application "System Events" to set frontmost of first process whose unix id is {app.pid} to true', timeout=20); time.sleep(1)
        x, y, bar, width = ready; got.clear()
        # frame pixels of a point in the page (1x display, frame as large as the screen)
        px = lambda cx, cy: f"{x + cx:.0f} {y + bar + cy:.0f}"
        if how == "pixels":
            print(run(CLIENT, "act", "--app", NAME, "--mode", "background", f"click {px(60, 75)}", "wait 300", f"click {px(400, 330)}", 'type "hello there"', "press return"))
        else:
            listed = run(CLIENT, "elements", "--app", NAME); time.sleep(1)
            listed = run(CLIENT, "elements", "--app", NAME); print("\n".join(listed.splitlines()[:30]))
            row = re.search(r"^#(\d+) .*\"Erika", listed, re.M); box = re.search(r"^#(\d+) AXText\S+ \"Message", listed, re.M)
            if not row or not box: print("not listed: row", row, "box", box)
            else:
                print(run(CLIENT, "elements", "--app", NAME, "--mode", "background", f"press #{row[1]}", f'type #{box[1]} "hello there"').split("\n  ", 1)[-1])
                print(run(CLIENT, "act", "--app", NAME, "--mode", "background", "press return"))
        time.sleep(1)
        mine = ""
        if user: user.wait(30); mine = run(CLIENT, "read", "--app", "TextEdit", "--id", "First Text View", timeout=15)
        sent = next((v for k, v in got if k == "SENT"), "")
        ok = sent in ("Erika: hello there", "Farah: hello there") and (not user or mine == "u" * 40); score += ok
        if user: print(f"the user's own window has: {mine!r} ({len(mine)} of 40)")
        print(f"page got: {got}\n>>> {'SENT TO THE RIGHT PERSON' if ok else 'FAILED'}", flush=True)
        run("screencapture", "-x", f"shots-bg/{which}-{where}-{how}.png")
print(f"\nRESULT {score}/{total}"); sys.stdout.flush(); os._exit(0)
