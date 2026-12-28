"""Pairs the release build by scanning the Mac app's real QR code with the emulator's camera. Usage: python3 release_test.py"""

import subprocess, threading, queue, time, re, os, hashlib, pathlib
TMP = os.environ.get("TANDEM_TMP", "/tmp/tandem-tests"); os.makedirs(TMP, exist_ok=True)
PKG = "app.tandem"; HOME = pathlib.Path.home(); fails = 0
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


S = TMP; APK_OLD = "dist/Tandem-1.2.apk"; APK = max(pathlib.Path("dist").glob("Tandem-Android-*.apk"), key=os.path.getmtime); NEW = APK.stem.split("-")[-1]
adb("emu", "kill"); time.sleep(4)
m = Mac(); m.until(r"port=[1-9]")
if "paired=true" in m.last: m.say("unpair"); m.until("paired=false")
m.say("pair"); m.until("tandem://pair"); m.say("qr"); open(S + "/qr.png", "wb").write(base64.b64decode(m.until("^QR", fresh=True)[3:])); t0 = time.time()
subprocess.Popen(["emulator", "-avd", "tandem", "-no-window", "-no-audio", "-no-boot-anim", "-no-snapshot", "-no-metrics", "-memory", "4096", "-camera-back", f"imagefile:{S}/qr.png"], stdout=open(S + "/emu.log", "w"), stderr=subprocess.STDOUT, start_new_session=True)
subprocess.run(["adb", "wait-for-device"], timeout=60)
while sh("getprop sys.boot_completed").strip() != "1": time.sleep(0.5)
print(f"      booted after {time.time()-t0:.0f} s"); print("     ", adb("install", "-r", APK_OLD).split()[-1:]); adb("logcat", "-c")
sh(f"am start -n {MAIN} --es pair 'tandem://pair?v=1&s={'A'*43}&h=10.0.2.2:47899'"); time.sleep(2)
check("release build ignores the test entry point", "Connecting" not in ui() and wait_ui("Scan code") is not None)
press("Scan code")
for _ in range(6):
    x = ui(); subprocess.run(f"adb exec-out screencap -p > {S}/perm{_}.png", shell=True)
    if not re.search("permissioncontroller", x): break
    press("Allow|While using the app|Only this time")
time.sleep(1); subprocess.run(f"adb exec-out screencap -p > {S}/cam.png", shell=True); st = m.until("confirming", secs=30); print(f"      scanned after {time.time()-t0:.0f} s")
code = st and re.search(r'code: "(\d{6})"', st).group(1)
if check("release build reads the Mac's QR code with the camera", bool(code), ui()[:1500]):
    check("both show the same six digits", wait_ui(f"{code[:3]} {code[3:]}") is not None); subprocess.run(f"adb exec-out screencap -p > {S}/r_code.png", shell=True)
    m.say("yes"); check("pairs and connects", m.until("paired=true", "wifi=true") is not None and wait_ui("Connected by Wi-Fi") is not None)
    m.say("copy " + b64("release ✓")); time.sleep(1.5); m.say("copy " + b64("")); time.sleep(0.6); press("Send clipboard"); check("text goes both ways", paste(m, "release ✓"))
    m.say("make rel.bin 100000000"); h = m.until("^MADE", fresh=True)[5:]; t = time.time(); ok = m.until("rel.bin:done", secs=40)
    check(f"100 MB file arrives intact ({100/(time.time()-t):.0f} MB/s in the emulator)", bool(ok) and sh("sha256sum /sdcard/Download/Tandem/rel.bin").split()[:1] == [h], m.last); sh("rm -f /sdcard/Download/Tandem/rel.bin")
    check("release build cannot be inspected with debug tools", "not debuggable" in subprocess.run(["adb", "shell", f"run-as {PKG} ls"], capture_output=True, text=True).stderr)
    print("     ", adb("install", "-r", str(APK)).split()[-1:]); m.until("wifi=false", secs=8, fresh=True)
    check(f"updating 1.2 to {NEW} keeps the pairing and reconnects", m.until("wifi=true", secs=30) is not None and f"versionName={NEW}" in sh(f"dumpsys package {PKG}"), m.last)
    adb("reboot"); time.sleep(3); subprocess.run(["adb", "wait-for-device"]); m.until("wifi=false", secs=5, fresh=True)
    end = time.time() + 70; seen = False
    while time.time() < end and not seen: seen = "Connected by Wi-Fi" in sh("dumpsys notification --noredact | grep -A3 android.text"); time.sleep(1)
    check("reconnects by itself after the phone restarts", seen)
crash = adb("logcat", "-d", "-s", "AndroidRuntime:E"); check("no Android crashes", "FATAL" not in crash, crash[-1500:])
m.say("unpair"); time.sleep(1); m.p.kill(); print(f"RESULT release: {fails} failed")
