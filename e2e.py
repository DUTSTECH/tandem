"""Drives the real Android app (emulator) against the sandboxed Mac test app. Usage: python3 e2e.py"""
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
def expand():
    """Opens Tandem's notification if other notices have collapsed it."""
    for _ in range(4):
        x = ui()
        if 'text="Send clipboard"' in x: return
        t = re.search(r'text="Connected[^"]*"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', x); y = t and (int(t.group(2)) + int(t.group(4))) // 2
        near = [tuple(map(int, b)) for b in re.findall(r'content-desc="Expand"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', x)]
        if y and near: a, b, c, d = min(near, key=lambda n: abs((n[1] + n[3]) // 2 - y)); sh(f"input tap {(a+c)//2} {(b+d)//2}")
        time.sleep(1)
MAIN = f"{PKG}/app.tandem.MainActivity"
def home(): sh(f"am start -W -n {MAIN} >/dev/null"); time.sleep(0.3)

adb("logcat", "-c"); sh("cmd statusbar collapse"); sh(f"am force-stop {PKG}"); m = Mac(); m.until(r"port=[1-9]")
if "paired=true" in m.last: m.say("unpair"); m.until("paired=false")
shot(m, "welcome"); m.say("pair"); m.until("tandem://pair"); keep = m.last; shot(m, "qr"); m.last = keep; uri = re.search(r'tandem://[^"]+', m.until("tandem://pair")).group(0); port = re.search(r"port=(\d+)", m.last).group(1)
uri = re.sub(r"&h=.*", f"&h=10.0.2.2:{port}", uri)
sh(f"am start -n {MAIN} --es pair '{uri}'"); st = m.until("confirming", secs=25)
code = st and re.search(r'code: "(\d{6})"', st).group(1)
check("phone and Mac show the same six digits", bool(code) and wait_ui(f"{code[:3]} {code[3:]}") is not None, st); adb("exec-out", "true")
shot(m, "confirm")
m.say("yes"); check("Mac connects after confirming", m.until("paired=true", "wifi=true") is not None, m.last)
check("phone shows it is connected", wait_ui("Connected by Wi-Fi") is not None)

import sys
if "quick" not in sys.argv:
    t = "From Mac: héllo 👋 " + str(time.time()); m.say("copy " + b64(t)); time.sleep(1.5)
    m.say("copy " + b64("something else")); time.sleep(0.2)
    # Bringing the phone's clipboard back proves what was on it.
    m2 = "Second " + t; m.say("copy " + b64(m2)); time.sleep(1.5); sh("input keyevent KEYCODE_HOME"); time.sleep(0.5)
    home(); m.say("secret " + b64("hunter2-password")); time.sleep(1.5); tap("Send clipboard")
    check("Mac text reaches the phone while Tandem is in the background, and private items never do", paste(m, m2))
    sh(f"am start -a android.intent.action.PROCESS_TEXT -t text/plain -n {PKG}/app.tandem.CopyTextActivity --es android.intent.extra.PROCESS_TEXT 'Selected-on-phone'")
    check("Copy to Mac from selected text", paste(m, "Selected-on-phone"))
    sh(f"am start -a android.intent.action.SEND -t text/plain -n {PKG}/app.tandem.ShareActivity --es android.intent.extra.TEXT 'Shared-link'")
    check("Share menu text", paste(m, "Shared-link"))
    sh("cmd statusbar expand-notifications"); time.sleep(1.2); expand()
    subprocess.run(f"adb exec-out screencap -p > {TMP}/e_notif.png", shell=True); sh("cmd statusbar collapse"); time.sleep(0.5)

    tag = f"tandem-check-{int(time.time())}"
    src = f"/sdcard/Download/{tag}.bin"; sh(f"dd if=/dev/urandom of={src} bs=1048576 count=40 2>/dev/null; content call --uri content://media --method scan_file --arg {src} >/dev/null")
    want = sh(f"sha256sum {src}").split()[0]
    def arrived(name, sent=True):
        ok = sent and m.until(re.escape(f"{tag}.bin") + ":done", secs=25)
        m.say(f"take {tag}.bin"); got = m.until("^TOOK", fresh=True); check(name, got == f"TOOK {want} quarantined=true", got)
    sh('am start -a android.intent.action.VIEW -d "content://com.android.externalstorage.documents/document/primary%3ADownload" -t vnd.android.document/directory'); time.sleep(1)
    press(re.escape(f"{tag}.bin"), hold=True); press("Share"); press("Send to Mac|Tandem")
    arrived("40 MB file from the Files app's Share menu arrives intact")
    m.say("copy " + b64("reset")); time.sleep(0.5); home(); press("Send files"); 
    time.sleep(1.5)
    if "documentsui" not in ui(): print("      picker not open")
    if not wait_ui(re.escape(f"{tag}.bin"), 4): press("Show roots"); press("Downloads")
    m.say("take none"); m.until("^TOOK", fresh=True); m.last = ""; press(re.escape(f"{tag}.bin")); arrived("the app's own file picker works")
    # Two photos through Android's photo picker, compared byte for byte. The picker gives them names of its own.
    want2 = set()
    for i, side in enumerate((300, 340)):
        f = f"{TMP}/{tag}-{i}.jpg"; subprocess.run(["sips", "-s", "format", "jpeg", "-z", str(side), str(side), "mac/.build/Tandem.iconset/icon_512x512.png", "--out", f], capture_output=True, check=True)
        want2.add(hashlib.sha256(open(f, "rb").read()).hexdigest()); p = f"/sdcard/Pictures/{tag}-{i}.jpg"; adb("push", f, p); sh(f"content call --uri content://media --method scan_file --arg {p}")
    ids = [r for r in re.findall(r"_id=(\d+), _display_name=(\S+)", sh("content query --uri content://media/external/images/media --projection _id:_display_name")) if r[1].startswith(tag)]
    def photos(open_picker, name):
        cell = r'content-desc="Photo taken[^"]*"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"'
        time.sleep(0.5); open_picker(); wait_ui(cell, 10); time.sleep(1)
        for i in (0, -1):   # a chosen photo gets another label, so the last match is always the other one
            c = re.findall(cell, ui())
            if c: a, b, c, d = map(int, c[i]); sh(f"input tap {(a+c)//2} {(b+d)//2}"); time.sleep(1)
        subprocess.run(f"adb exec-out screencap -p > {TMP}/photos.png", shell=True)
        press(r"Add.*|Done.*"); time.sleep(3); got = set()
        for n, _ in ids: m.say(f"take {n}.jpg"); l = m.until("^TOOK", fresh=True); got.add((l or "TOOK none").split()[1])
        check(name, len(ids) == 2 and got == want2, f"{ids} {got}")
    home(); photos(lambda: press("Send photos"), "photos from the photo picker arrive intact")
    def from_notification(): sh("input keyevent KEYCODE_HOME"); sh("cmd statusbar expand-notifications"); time.sleep(1); expand(); press("Send photos")
    photos(from_notification, "the notification's photo button works")
    for i in range(2): sh(f"rm /sdcard/Pictures/{tag}-{i}.jpg; content call --uri content://media --method scan_file --arg /sdcard/Pictures/{tag}-{i}.jpg")
    m.say("copy " + b64("via notification")); time.sleep(1.5); sh("input keyevent KEYCODE_HOME"); m.say("copy " + b64("")); sh("cmd statusbar expand-notifications"); time.sleep(1); expand(); press("Send clipboard")
    check("the notification button sends the phone's clipboard", paste(m, "via notification"))
    sh(f"rm {src}")
    m.say(f"make {tag}-mac.pdf 40000000"); h = m.until("^MADE", fresh=True)[5:]; ok = m.until(f"{tag}-mac.pdf:done", secs=30)
    check("40 MB file from the Mac arrives intact", bool(ok) and sh(f"sha256sum /sdcard/Download/Tandem/{tag}-mac.pdf").split()[:1] == [h], m.last)
    sh(f"rm -f /sdcard/Download/Tandem/{tag}-mac.pdf")

    shot(m, "home")
    # Another app tries to make Tandem send its own private files.
    for u in (f"file:///data/user/0/{PKG}/shared_prefs/tandem.xml", f"file:///data/data/{PKG}/no_backup/link", f"content://{PKG}.provider/x"):
        sh(f"am start -a android.intent.action.SEND -t text/plain -n {PKG}/app.tandem.ShareActivity --eu android.intent.extra.STREAM '{u}'")
    sh(f"am start -a android.intent.action.SEND_MULTIPLE -t text/plain -n {PKG}/app.tandem.ShareActivity"); time.sleep(1.5)
    check("other apps cannot make Tandem send its private files", m.until("tandem.xml|:link|/link", secs=2, fresh=True) is None, m.last)
home()
sh("cmd statusbar collapse"); home(); sh("cmd wifi set-wifi-enabled disabled"); check("losing Wi-Fi is noticed, with no fallback to mobile data", wait_ui("Not connected", 15) is not None); time.sleep(3)
check("still not connected over mobile data", "Not connected" in ui())
m.say("copy " + b64("copied while offline")); time.sleep(0.5)
sh("cmd wifi set-wifi-enabled enabled"); check("reconnects when Wi-Fi returns", wait_ui("Connected by Wi-Fi", 40) is not None)
time.sleep(1); m.say("copy " + b64("")); time.sleep(0.8); press("Send clipboard"); subprocess.run(f"adb exec-out screencap -p > {TMP}/apart.png", shell=True); check("text copied while apart arrives after reconnecting", paste(m, "copied while offline"))
sh(f"am start -n {MAIN} --ez probe true"); time.sleep(1); check("Android lets Tandem clear remembered Bluetooth services", "refresh available" in adb("logcat", "-d", "-s", "TandemProbe"), adb("logcat", "-d", "-s", "TandemProbe"))
m.p.kill(); check("phone says why it cannot connect, and offers to try again", (x := wait_ui("Wi-Fi: Your Mac", 25)) is not None and "Try again now" in x and "Bluetooth: " in x)
subprocess.run(f"adb exec-out screencap -p > {TMP}/why.png", shell=True)
sh("input keyevent KEYCODE_HOME"); time.sleep(25); m = Mac(); m.until("paired=true"); t0 = time.time(); home()
check("opening the app reconnects straight away", m.until("wifi=true", secs=9) is not None, m.last); print(f"      took {time.time()-t0:.1f} s")
m.p.kill(); sh("input keyevent KEYCODE_HOME"); time.sleep(20); m = Mac(); t0 = time.time(); check("reconnects by itself within 25 s, without opening the app", m.until("paired=true", "wifi=true", secs=28) is not None, m.last); print(f"      took {time.time()-t0:.1f} s"); home()
m.p.kill(); time.sleep(1); m = Mac(); check("reconnects after the Mac app restarts", m.until("paired=true", "wifi=true", secs=45) is not None, m.last)
sh(f"am force-stop {PKG}"); home(); check("reconnects after the phone app restarts", m.until("wifi=true", secs=25, fresh=True) is not None, m.last)
time.sleep(1); subprocess.run(f"adb exec-out screencap -p > {TMP}/e_home.png", shell=True)
for _ in range(3): sh("input swipe 500 1900 500 400 200")
time.sleep(0.5); subprocess.run(f"adb exec-out screencap -p > {TMP}/e_home2.png", shell=True)
tap("Unpair Mac|Unpair "); time.sleep(0.7); tap("^Unpair$|Unpair(?=\")"); check("unpairing on the phone unpairs the Mac", m.until("paired=false", secs=10, fresh=True) is not None, m.last)
check("the phone deletes its key", "link" not in sh(f"run-as {PKG} ls no_backup"))
crash = adb("logcat", "-d", "-s", "AndroidRuntime:E"); check("no Android crashes", "FATAL" not in crash, crash[-1500:])
m.p.kill(); print(f"RESULT e2e: {fails} failed")
