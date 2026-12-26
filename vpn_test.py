"""Checks Tandem in the emulator while another app runs a VPN. Usage: python3 vpn_test.py"""
import base64, subprocess, threading, queue, time, re, os, hashlib, pathlib
TMP = os.environ.get("TANDEM_TMP", "/tmp/tandem-tests"); os.makedirs(TMP, exist_ok=True)
PKG = "app.tandem.debug"; HOME = pathlib.Path.home(); fails = 0
def adb(*a, **k): return subprocess.run(["adb", *a], capture_output=True, text=True, **k).stdout
def sh(c): return adb("shell", c)
def check(name, ok, detail=""):
    global fails; fails += not ok; print(("ok    " if ok else "FAIL  ") + name, "" if ok else detail, flush=True); return ok
class Mac:
    def __init__(s):
        s.p = subprocess.Popen(["mac/.build/TandemTest.app/Contents/MacOS/Tandem"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True); s.q = queue.Queue(); s.last = ""
        threading.Thread(target=lambda: [s.q.put(l.strip()) for l in s.p.stdout], daemon=True).start()
    def say(s, t): s.p.stdin.write(t + "\n"); s.p.stdin.flush()
    def until(s, *want, secs=20, fresh=False):
        if fresh: s.last = ""
        end = time.time() + secs
        while not all(re.search(w, s.last) for w in want):
            try: s.last = s.q.get(timeout=max(0.01, end - time.time()))
            except queue.Empty: return None
        return s.last
def ui(): sh("uiautomator dump /sdcard/u.xml >/dev/null"); return sh("cat /sdcard/u.xml")
def shot(m, name):
    m.say("shot"); l = m.until("^SHOT", secs=5, fresh=True)
    if l: open(f"{TMP}/mac_{name}.png", "wb").write(base64.b64decode(l[5:]))
def wait_ui(text, secs=12):
    end = time.time() + secs
    while time.time() < end:
        x = ui()
        if re.search(text, x): return x
    return None
def tap(text):
    x = wait_ui(text)
    m = x and re.search(r'text="[^"]*(?:%s)[^"]*"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"' % text, x)
    if not m: return False
    a, b, c, d = map(int, m.groups()); sh(f"input tap {(a+c)//2} {(b+d)//2}"); return True
def press(text, hold=False):
    x = wait_ui(text); n = x and re.search(r'<node[^>]*(?:text|content-desc)="(?:%s)"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"' % text, x)
    if not n: print("      not on screen:", text, re.findall(r'(?:text|content-desc)="([^"]+)"', x or ui())[:25]); return False
    p = list(map(int, n.groups())); X, Y = (p[0]+p[2])//2, (p[1]+p[3])//2
    sh(f"input swipe {X} {Y} {X} {Y} 900" if hold else f"input tap {X} {Y}"); time.sleep(0.7); return True
import base64
b64 = lambda t: base64.b64encode(t.encode()).decode()
def paste(m, want, secs=8):
    end = time.time() + secs; got = None
    while time.time() < end:
        m.say("paste"); l = m.until(r"^PASTE", secs=3, fresh=True); got = base64.b64decode(l[6:]).decode() if l and len(l) > 6 else ""
        if got == want: return True
        time.sleep(0.2)
    print("      got", repr(got)[:80]); return False
MAIN = f"{PKG}/app.tandem.MainActivity"
def home(): sh(f"am start -W -n {MAIN} >/dev/null"); time.sleep(0.3)

adb("logcat", "-c"); sh(f"am force-stop {PKG}"); m = Mac(); m.until(r"port=[1-9]")
if "paired=true" in m.last: m.say("unpair"); m.until("paired=false")
shot(m, "welcome"); m.say("pair"); m.until("tandem://pair"); keep = m.last; shot(m, "qr"); m.last = keep; uri = re.search(r'tandem://[^"]+', m.until("tandem://pair")).group(0); port = re.search(r"port=(\d+)", m.last).group(1)
uri = re.sub(r"&h=.*", f"&h=10.0.2.2:{port}", uri)
sh(f"am start -n {MAIN} --es pair '{uri}'"); st = m.until("confirming", secs=25)
code = st and re.search(r'code: "(\d{6})"', st).group(1)
check("phone and Mac show the same six digits", bool(code) and wait_ui(f"{code[:3]} {code[3:]}") is not None, st); adb("exec-out", "true")
shot(m, "confirm")
m.say("yes"); check("Mac connects after confirming", m.until("paired=true", "wifi=true") is not None, m.last)
check("phone shows it is connected", wait_ui("Connected by Wi-Fi") is not None)

V = "app.tandem.vpntest"; sh(f"appops set {V} ACTIVATE_VPN allow")
def vpn(mode):
    global m
    m.p.kill(); sh(f"am start -n {V}/.Go --es mode {mode}"); time.sleep(3); m = Mac(); m.until("paired=true"); home()
vpn("part"); check("connects while a VPN that leaves local addresses alone is on", m.until("wifi=true", secs=25) is not None, re.findall(r'text="(Wi-Fi:[^"]*)', ui())); print("      VPN on:", "VPN" in sh("dumpsys connectivity | grep -E 'NetworkAgentInfo.*VPN' | head -1"))
vpn("all"); x = wait_ui("VPN or ad blocker", 40); check("says a VPN is in the way when it takes everything", x is not None, re.findall(r'text="(Wi-Fi:[^"]*|Not conn[^"]*|Connected[^"]*)', ui())); print("     ", re.findall(r'text="(Wi-Fi:[^"]*)', x or ""))
subprocess.run(f"adb exec-out screencap -p > {TMP}/vpn.png", shell=True)
vpn("off"); check("connects again once it is off", m.until("wifi=true", secs=25) is not None, m.last)
crash = adb("logcat", "-d", "-s", "AndroidRuntime:E"); check("no Android crashes", "FATAL" not in crash, crash[-1500:])
m.say("unpair"); time.sleep(1); m.p.kill(); print(f"RESULT vpn: {fails} failed")
