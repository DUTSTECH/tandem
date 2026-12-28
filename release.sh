#!/bin/zsh
# Builds, checks and publishes both apps as one GitHub release. Runs by itself after every commit on main (see .githooks/post-commit).
# `release.sh --dry-run` does everything except publish, and also works before committing: it uses the next commit's version.
# To commit without a release: TANDEM_NO_RELEASE=1 git commit ...
set -e -o pipefail; setopt null_glob; cd "${0:a:h}"; export PATH=$PATH:/opt/homebrew/bin:/usr/local/bin
[[ -f .toolchain/env.sh ]] && . .toolchain/env.sh
ANDROID_CERT=ef9fa5ab41400b9c8a8f055922a871cca17314e43906a88716a809a92cf3b652   # the public fingerprint that phones expect in an update
L=$(mktemp -d); dry=; [[ $1 == --dry-run ]] && dry=1
stop() { echo "Not released: $1"; [[ -n $2 ]] && tail -25 "$2"; exit 1; }
say() { echo "· $1"; }

if [[ -n $dry ]]; then [[ -z "$(git status --porcelain)" ]] || export TANDEM_BUILD=$(( $(git rev-list --count HEAD) + 5 ))
else
  [[ "$(git branch --show-current)" == main ]] || stop "only main is released."
  [[ -z "$(git status --porcelain)" ]] || stop "there are changes that are not committed."
  git fetch -q origin main || stop "GitHub cannot be reached. Run ./release.sh later."
  git merge-base --is-ancestor origin/main HEAD || stop "GitHub has commits that this Mac does not. Run git pull first."
fi
V=$(./version.sh | cut -d' ' -f1); B=$(./version.sh | cut -d' ' -f2)
[[ -n $dry ]] || ! gh release view v$V >/dev/null 2>&1 || stop "version $V is already out. Every release needs a new commit."
pkg=dist/Tandem-Mac-Installer-$V.pkg un=dist/Tandem-Mac-Uninstaller-$V.pkg apk=dist/Tandem-Android-$V.apk

say "Tandem $V: looking for anything private"
for f in android/release.keystore android/keystore.properties mac/signing.keychain-db mac/signing.password; do
  [[ -f $f ]] || stop "$f is missing. Updates must be signed with the same keys as before."
  git ls-files --error-unmatch $f >/dev/null 2>&1 && stop "$f must never be in git."
done
passwords() { { sed -n 's/^password=//p' android/keystore.properties; cat mac/signing.password; } | grep -v '^$'; }   # never written to a file
[[ $(passwords | wc -l) -ge 2 ]] || stop "a signing password is missing."
if [[ $({ git log -p --all; git ls-files -coz --exclude-standard | xargs -0 cat; } | grep -acF -f <(passwords)) -ne 0 ]]; then stop "a signing password is in the project."; fi
./check-private.py > $L/private.log || stop "personal details are in the project." $L/private.log

say "building"
(cd ${TW:-$PWD}/android && gradle -q :app:assembleRelease :core:compileHarnessKotlin > $L/android.log 2>&1) & android=$!
{ mac/build-app.sh && (cd mac && swift build --product tandem-peer) && mac/build-app.sh test; } > $L/mac.log 2>&1 || stop "the Mac app does not build." $L/mac.log
wait $android || stop "the phone app does not build." $L/android.log
mac/build-installer.sh > $L/installer.log 2>&1 || stop "the installer does not build." $L/installer.log
cp android/app/build/outputs/apk/release/app-release.apk $apk

say "testing"
./run-tests.sh > $L/tests.log 2>&1; [[ $(grep -cE '^RESULT .* 0 failed$' $L/tests.log) -eq 12 ]] || stop "a test failed." $L/tests.log
tools=($ANDROID_HOME/build-tools/*); tools=$tools[-1]
[[ "$($tools/apksigner verify --print-certs $apk | sed -n 's/.*certificate SHA-256 digest: //p' | sort -u)" == $ANDROID_CERT ]] || stop "the phone app has the wrong signature."
[[ "$($tools/aapt2 dump badging $apk)" == *"package: name='app.tandem' versionCode='$B' versionName='$V'"* ]] || stop "the phone app has the wrong version."
pkgutil --expand-full $pkg $L/pkg; app=$L/pkg/part.pkg/Payload/Tandem.app
codesign --verify --strict -R="identifier app.tandem.mac and certificate leaf = H\"$(<mac/signing.sha1)\"" $app || stop "the Mac app has the wrong signature."
[[ "$(defaults read $app/Contents/Info.plist CFBundleVersion)" == $B ]] || stop "the Mac app has the wrong version."
diff <(codesign -d --entitlements - --xml $app 2>/dev/null | plutil -convert xml1 -o - -) <(plutil -convert xml1 -o - mac/Tandem.entitlements) >/dev/null || stop "the Mac app has the wrong permissions."
! grep -aq -e --login-item -e tandem-peer $app/Contents/MacOS/Tandem || stop "the Mac app has test code in it."
./check-private.py $pkg $un $apk > $L/private.log || stop "personal details are in the built files." $L/private.log
[[ -z $dry ]] || { rm -r $L; say "everything passed. Nothing was published."; ls -lh $pkg $un $apk | awk '{print "  " $5, $NF}'; exit 0; }

say "publishing"
git push -q origin main || stop "the commit could not be pushed."
{ git log -1 --format=%B | sed '/^Co-Authored-By:/d'; echo; echo "**Mac:** open the installer. It installs Tandem or updates it, and keeps the pairing. The uninstaller removes it."
  echo "**Phone:** open the .apk on the phone. It installs over the old version and keeps the pairing."; echo; echo "macOS blocks the installer at first, because it is not from a registered developer: see Set up in the README."; } > $L/notes.md
gh release create v$V $pkg $un $apk --target "$(git rev-parse HEAD)" --title "Tandem $V" --notes-file $L/notes.md > /dev/null || stop "GitHub did not accept the release."
for f in $pkg $un $apk; do
  [[ "$(gh release view v$V --json assets --jq ".assets[] | select(.name == \"${f:t}\") | .digest")" == "sha256:$(shasum -a 256 $f | cut -d' ' -f1)" ]] || stop "${f:t} did not upload properly. Look at the release on GitHub."
done
rm -r $L; say "released: $(gh release view v$V --json url --jq .url)"
