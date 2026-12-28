# Shared by the installer and the uninstaller. Both run as the user, never as an administrator.
[[ "$HOME" == /Users/?* && -d "$HOME" && $UID != 0 ]] || { echo "Run this as a normal user."; exit 1; }

# Asks every running copy of @NAME@ to quit, by its identifier, so it can close its Bluetooth channel.
quit_app() {
  local pids p i
  pids=($(/usr/bin/osascript -l JavaScript <<'JS'
ObjC.import("AppKit")
const found = $.NSRunningApplication.runningApplicationsWithBundleIdentifier("@ID@"), pids = []
for (let i = 0; i < found.count; i++) { const a = found.objectAtIndex(i); pids.push(a.processIdentifier); a.terminate }
pids.join(" ")
JS
  ))
  for p in $pids; do
    for i in {1..600}; do kill -0 $p 2>/dev/null || break; sleep 0.1; done
    # Never force it: closing an app while macOS is asking about its key can crash the keychain service and lock the keychain.
    kill -0 $p 2>/dev/null && { echo "@NAME@ is still open. Answer any question it is asking, quit it, then run this again."; exit 1; }
  done
  return 0
}

# Prints the places where a copy of @NAME@ is. Checks the identifier, so another app with the same name is left alone.
copies() {
  local a
  for a in "$HOME/Applications/@NAME@.app" "/Applications/@NAME@.app"; do
    [[ -d "$a" && "$(/usr/bin/defaults read "$a/Contents/Info.plist" CFBundleIdentifier 2>/dev/null)" == "@ID@" ]] && print -r -- "$a"
  done
  return 0
}
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
