"""Runs ci/probe.swift against a chat page in real Chrome, with Chrome in front and then partly behind TextEdit."""
import http.server, json, os, subprocess, sys, threading, time

got = []
PAGE = """<!doctype html><title>Chat</title><body style="margin:0;font-family:sans-serif"><h1>Chat</h1>
<div id=b contenteditable style="position:fixed;left:20px;right:20px;top:200px;height:60px;border:2px solid #888;font-size:20px"></div><script>
const b=document.getElementById('b'), say=(k,v)=>fetch('/'+k,{method:'POST',body:JSON.stringify(v)});
for(const t of ['mousedown','mouseup','click']) addEventListener(t,e=>say(t,[e.clientX,e.clientY,document.hasFocus()]),true);
addEventListener('focus',()=>say('windowfocus',1)); addEventListener('blur',()=>say('windowblur',1)); b.onfocus=()=>say('boxfocus',1); b.oninput=()=>say('input',b.innerText);
b.onkeydown=e=>{say('key',e.key); if(e.key==='Enter'){e.preventDefault(); say('SENT',b.innerText); b.innerText=''}};
say('ready',[screenX,screenY,outerHeight-innerHeight,innerWidth]);</script>"""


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
        except subprocess.TimeoutExpired: p.kill(); return "TIMEOUT " + a[0]
        f.seek(0); return f.read().strip()


threading.Thread(target=http.server.ThreadingHTTPServer(("127.0.0.1", 8899), H).serve_forever, daemon=True).start()
print(run("swiftc", "-O", "-o", "/tmp/probe", "ci-probe.swift", timeout=240), flush=True)
for where in ("in front", "behind TextEdit"):
    got.clear(); run("pkill", "-x", "Google Chrome"); time.sleep(1)
    app = subprocess.Popen(["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", f"--user-data-dir=/tmp/c{len(where)}", "--no-first-run",
                            "--no-default-browser-check", "--disable-sync", "--use-mock-keychain", "--window-position=80,60", "--window-size=800,560",
                            "--app=http://127.0.0.1:8899/"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    end = time.time() + 60
    while time.time() < end and not any(k == "ready" for k, _ in got): time.sleep(0.2)
    ready = next((v for k, v in got if k == "ready"), None)
    print(f"\n===== Chrome {where}: ready {ready}", flush=True)
    if not ready: run("screencapture", "-x", f"shots-bg/{where[:6]}.png"); continue
    time.sleep(2)
    if where != "in front":
        print(run("open", "-a", "TextEdit", timeout=20)); time.sleep(3)
    else:
        print(run("osascript", "-e", f'tell application "System Events" to set frontmost of first process whose unix id is {app.pid} to true', timeout=20)); time.sleep(1)
    run("screencapture", "-x", f"shots-bg/{where[:6]}.png")
    x, y, bar, width = ready; got.clear()
    print(run("/tmp/probe", str(app.pid), str(x + width / 2), str(y + bar + 230)), flush=True)
    time.sleep(1); name = None
    for k, v in got:
        if k == "mark": print(f"\n  {v}:", end=" ")
        else: print(k if v in (1, 0) else f"{k}={v}", end="  ")
    print(flush=True)
sys.stdout.flush(); os._exit(0)
