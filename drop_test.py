"""Checks the box under the menu bar icon and dropping files on it. Build the test app first: mac/build-app.sh test

A small helper puts files on a pasteboard, as Finder does. No mouse is involved, so also try a real drag now and then."""
import subprocess,threading,queue,time,os
os.chdir(os.path.dirname(os.path.abspath(__file__)))
TMP = os.environ.get("TANDEM_TMP", "/tmp/tandem-tests"); os.makedirs(TMP+"/dragtest", exist_ok=True)
open(TMP+"/dragtest/hello.txt","w").write("hi"); open("from-project.txt","w").write("hi")
open(TMP+"/put.swift","w").write('''import AppKit
let b = NSPasteboard(name: .init("tandem.test.drag")); b.clearContents()
print(b.writeObjects(CommandLine.arguments.dropFirst().map { NSURL(fileURLWithPath: $0) }))''')
subprocess.run(["swiftc","-o",TMP+"/put",TMP+"/put.swift"],check=True)
p=subprocess.Popen(["mac/.build/TandemTest.app/Contents/MacOS/Tandem"],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,text=True); q=queue.Queue()
threading.Thread(target=lambda:[q.put(l.strip()) for l in p.stdout],daemon=True).start()
def ask(c,want="BOX"):
    p.stdin.write(c+"\n"); p.stdin.flush(); end=time.time()+5
    while time.time()<end:
        try:
            l=q.get(timeout=5)
            if l.startswith(want): return l
        except queue.Empty: break
fails=0
def check(n,ok,d=""):
    global fails; fails+=not ok; print("ok   " if ok else "FAIL ",n,"" if ok else d)
time.sleep(1.5); ask("box paired")
ask("box click"); time.sleep(.6); l=ask("box"); check("clicking the icon opens the box","open=true pinned=true" in l,l); print("    ",l)
ask("box elsewhere"); subprocess.run(["osascript","-e","return 1"]); time.sleep(.6); l=ask("box"); check("a click elsewhere leaves it open","open=true" in l,l)
ask("box click"); time.sleep(.6); l=ask("box"); check("clicking the icon again closes it","open=false" in l,l)
ask("box auto"); time.sleep(.6); ask("box elsewhere"); time.sleep(.6); l=ask("box"); check("a box that opened by itself closes on a click elsewhere","open=false" in l,l)
ask("box drag"); time.sleep(.2); a=ask("box"); time.sleep(1.4); l=ask("box"); check("a drag that ends somewhere else opens and closes it","open=true" in a and "open=false" in l,a+l)
D=os.path.abspath("from-project.txt"); S=TMP; assert os.path.exists(D)
l=ask("read "+D,"READ"); check("before a drop the sandbox blocks the file",l.endswith("blocked"),l)
subprocess.run([S+"/put",D,S+"/dragtest/hello.txt"],stdout=subprocess.DEVNULL)
ask("box click"); time.sleep(.6); ask("box elsewhere"); l=ask("box drop box"); check("dropping two files anywhere on the open box sends them","op=true lit=true took=true open=true problem=- files=[\"hello.txt\", \"from-project.txt\"]" in l,l); print("    ",l)
l=ask("read "+D,"READ"); check("after the drop Tandem can read it",l.endswith("allowed"),l)
ask("box click"); time.sleep(.6); subprocess.run([S+"/put",S+"/dragtest/hello.txt"],stdout=subprocess.DEVNULL)
l=ask("box drop icon"); time.sleep(.6); m=ask("box"); check("dropping on the icon sends it and shows the box","took=true" in l and "open=true" in m and m.count("hello.txt")==2,l+m)
subprocess.run([S+"/put",S+"/dragtest/missing.txt"],stdout=subprocess.DEVNULL); l=ask("box drop box"); check("a file that cannot be read says so","could not open missing.txt" in l,l)
os.remove(D); p.stdin.close(); p.wait(5); print("RESULT",fails,"failed")
