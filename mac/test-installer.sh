#!/bin/zsh
# Installs, updates and uninstalls for real, using the test app's own name and identifier. The real Tandem is not touched.
# The test app never uses the keychain or Downloads, so this does not make macOS or security apps ask anything.
cd "${0:a:h}"; . ./sign.zsh; ID=app.tandem.mac.trial; APP=.build/trial.app; P=.build/packages; bad=0
MAIN="/Applications/Tandem Trial.app"; HOMEAPP="$HOME/Applications/Tandem Trial.app"; KEEP="$PWD/.build/received.txt"
check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1"; bad=1; fi; }
version() { defaults read "$1/Contents/Info.plist" CFBundleVersion 2>/dev/null; }
running() { pgrep -f "^$1/Contents/MacOS/Tandem" | tr '\n' ' '; }
run() { local a="$1"; shift; "$a/Contents/MacOS/Tandem" "$@"; }
use() { installer -pkg "$1" -target CurrentUserHomeDirectory > .build/installer.log 2>&1 || { cat .build/installer.log; return 1; }; }
opened() { for i in {1..40}; do [[ $(running "$1" | wc -w) -eq 1 ]] && return 0; sleep 0.1; done; return 1; }
older() {   # like 1.4: no lasting signature, and no clean-up of its own
  ditto $APP "$MAIN"; plutil -replace CFBundleVersion -string 5 "$MAIN/Contents/Info.plist"
  codesign --force --sign - --options runtime --entitlements Tandem.entitlements "$MAIN" 2>/dev/null; run "$MAIN" --mark "$KEEP"; open "$MAIN"; opened "$MAIN"
}
real() { pgrep -f '^/Applications/Tandem.app/'; ls -ld /Applications/Tandem.app "$HOME/Applications/Tandem.app" 2>&1; defaults read /Applications/Tandem.app/Contents/Info.plist CFBundleVersion 2>&1; }

if [[ -e "$MAIN" || -e "$HOMEAPP" ]]; then echo "A test copy is already installed. Remove it first."; exit 1; fi
./build-app.sh test > /dev/null || exit 1
ditto .build/TandemTest.app $APP; plutil -replace CFBundleIdentifier -string $ID $APP/Contents/Info.plist; plutil -replace CFBundleName -string "Tandem Trial" $APP/Contents/Info.plist
for b in 102 101; do
  plutil -replace CFBundleVersion -string $b $APP/Contents/Info.plist; plutil -replace CFBundleShortVersionString -string 1.$(( b - 1 )) $APP/Contents/Info.plist
  sign $APP && ./build-installer.sh test > /dev/null || exit 1
done
one=$P/Tandem-Trial-Mac-Installer-1.100.pkg two=$P/Tandem-Trial-Mac-Installer-1.101.pkg un=$P/Tandem-Trial-Mac-Uninstaller-1.100.pkg before=$(real); echo keep > "$KEEP"

echo "-- update from a version before 1.5, while it is open"
older; check "opens at login, to begin with" '[[ "$(run "$MAIN" --login-item-on)" == *on ]]'
check "installs without administrator rights" 'use $one'
check "replaces the old copy in the same place, and opens" 'opened "$MAIN" && [[ $(version "$MAIN") == 101 && ! -e "$HOMEAPP" ]]'
check "signature and permissions are intact" 'codesign --verify --strict -R="identifier $ID and certificate leaf = H\"$(<signing.sha1)\"" "$MAIN" && diff <(codesign -d --entitlements - --xml "$MAIN" 2>/dev/null) <(codesign -d --entitlements - --xml $APP 2>/dev/null)'
check "settings are kept" '[[ "$(run "$MAIN" --marks)" == "marked, link" ]]'
check "still opens at login" '[[ "$(run "$MAIN" --login-item)" == *on ]]'

echo "-- update from 1.5 or later, while it is open"
was=$(running "$MAIN"); check "installs" 'use $two'
check "replaces it and opens again" 'opened "$MAIN" && [[ $(version "$MAIN") == 102 && "$(running "$MAIN")" != "$was" ]]'
check "settings are kept" '[[ "$(run "$MAIN" --marks)" == "marked, link" ]]'
check "still opens at login" '[[ "$(run "$MAIN" --login-item)" == *on ]]'
check "installing the same version again works" 'use $two && opened "$MAIN"'

echo "-- an app that is busy, for example while macOS is asking about its key"
p=$(running "$MAIN"); kill -STOP ${=p}; use $two & job=$!; sleep 7; check "waits for it instead of forcing it closed" 'kill -0 ${=p} 2>/dev/null'
kill -CONT ${=p}; check "then installs" 'wait $job && opened "$MAIN" && [[ "$(running "$MAIN")" != "$p" ]]'

echo "-- uninstall"
check "uninstalls while open" 'use $un'
check "app is gone and closed" '[[ ! -e "$MAIN" && ! -e "$HOMEAPP" && -z "$(running "$MAIN")" ]]'
check "installer receipt is gone" '! pkgutil --volume ~ --pkgs | grep -q "$ID"'
ditto $APP "$MAIN"; check "settings are gone" '[[ "$(run "$MAIN" --marks)" == "no setting, no link" ]]'; check "login item is gone" '[[ "$(run "$MAIN" --login-item)" == *off ]]'; rm -r "/Applications/Tandem Trial.app"
check "files outside its own folder are left alone" '[[ "$(<"$KEEP")" == keep ]]'
check "uninstalling again is harmless" 'use $un'

echo "-- a different app with the same name is in the way"
mkdir -p "$MAIN/Contents" && plutil -create xml1 "$MAIN/Contents/Info.plist" && plutil -insert CFBundleIdentifier -string com.example.other "$MAIN/Contents/Info.plist"
check "installs in the home folder instead" 'use $one && opened "$HOMEAPP"'
check "uninstalls from there" 'use $un && [[ ! -e "$HOMEAPP" && -z "$(running "$HOMEAPP")" ]]'
check "the other app is left alone" '[[ "$(defaults read "$MAIN/Contents/Info.plist" CFBundleIdentifier)" == com.example.other ]]'; rm -r "/Applications/Tandem Trial.app"

echo "-- uninstall a version from before 1.5"
older; check "uninstalls it too" 'use $un && [[ ! -e "$MAIN" && -z "$(running "$MAIN")" ]]'
ditto $APP "$MAIN"; check "its settings are gone" '[[ "$(run "$MAIN" --marks)" == "no setting, no link" ]]'; rm -r "/Applications/Tandem Trial.app"
check "the real Tandem was not touched" '[[ "$(real)" == "$before" ]]'
echo "folders that macOS keeps for every app:"; ls -d ~/Library/{Containers,"Application Scripts",Preferences,Caches,Receipts}/$ID*(N) | sed "s#^$HOME#  ~#"
(( bad )) && echo "RESULT failed" || echo "RESULT all passed"; exit $bad
