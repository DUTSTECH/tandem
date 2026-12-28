#!/usr/bin/env python3
"""Refuses anything personal: looks for this Mac's user, computer and email names in every tracked or new file, in every commit,
and inside the built files given as arguments (.apk, .pkg, .app). The names are read from the Mac at run time, never written here."""
import os, pathlib, re, subprocess, sys, tempfile, zipfile

def out(*c): return subprocess.run(c, capture_output=True).stdout
def text(*c): return out(*c).decode(errors="replace").strip()

full = text("id", "-F")
words = {text("id", "-un"), full, text("scutil", "--get", "LocalHostName"), text("scutil", "--get", "ComputerName"), str(pathlib.Path.home()),
         text("git", "config", "--global", "user.email"), text("git", "config", "--global", "user.name"), *os.environ.get("TANDEM_PRIVATE", "").split(",")}
owner = text("git", "remote", "get-url", "origin").split("/")[-2:-1]   # the account that owns the repository is public anyway
words = {w for w in words if len(w) >= 4 and w not in owner}
surname = {w for w in full.split()[1:] if len(w) >= 4}
EMAIL = re.compile(rb"[\w.+-]+@[\w-]+\.(?:com|net|org|me|edu|io)\b", re.I); FINE = re.compile(rb"noreply|example\.|@(?:2x|3x)", re.I)
problems = []

def find(where, data, plain):
    low = data.lower()
    for w in words | (surname if plain else set()):
        if w.lower().encode() in low or w.lower().encode("utf-16-le") in low: problems.append(f"{where}: {'a name of this Mac or its user'}")
    if b"/Users/" in data and re.search(rb"/Users/[a-z][\w.-]+/", data): problems.append(f"{where}: a path in someone's home folder")
    if plain and any(not FINE.search(m) for m in EMAIL.findall(data)): problems.append(f"{where}: an email address")

def folder(name, root):
    for f in pathlib.Path(root).rglob("*"):
        find(f"{name} > {f.relative_to(root)}", f.name.encode(), False)
        if f.is_file() and not f.is_symlink(): find(f"{name} > {f.relative_to(root)}", f.read_bytes(), False)

for f in out("git", "ls-files", "-coz", "--exclude-standard").split(b"\0"):
    p = pathlib.Path(os.fsdecode(f))
    if f and p.is_file(): find(str(p), f + b"\n" + p.read_bytes(), True)
for c in text("git", "rev-list", "--all").split():
    find(f"commit {c[:7]}", out("git", "show", "--format=%an %ae %cn %ce%n%B", "--text", c), True)
for a in sys.argv[1:]:
    n = pathlib.Path(a).name
    if a.endswith(".apk"):
        with zipfile.ZipFile(a) as z:
            for i in z.namelist(): find(f"{n} > {i}", i.encode() + b"\n" + z.read(i), False)
        find(n, pathlib.Path(a).read_bytes(), False)
    elif a.endswith(".pkg"):
        find(f"{n} contents list", out("xar", "--dump-toc=-", "-f", a), True)
        with tempfile.TemporaryDirectory() as t:
            subprocess.run(["pkgutil", "--expand-full", a, t + "/x"], check=True); folder(n, t + "/x")
    else: folder(n, a)
for p in sorted(set(problems)): print("PRIVATE ", p)
print(f"checked {len(words) + len(surname)} names in the project, its commits and {len(sys.argv) - 1} built files: {len(set(problems))} problems"); sys.exit(bool(problems))
