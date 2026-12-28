#!/bin/zsh
# Updates Tandem on this Mac to the latest release, and fetches the phone app. Needs the GitHub tool, gh, signed in.
set -e -o pipefail; cd "${0:a:h}"; export PATH=$PATH:/opt/homebrew/bin:/usr/local/bin
V=$(gh release view --json tagName --jq .tagName); V=${V#v}; mkdir -p dist; W=$(mktemp -d)
have=; for a in "$HOME/Applications/Tandem.app" /Applications/Tandem.app; do [[ -d $a ]] && have=$(defaults read $a/Contents/Info.plist CFBundleShortVersionString); done
if [[ $have == $V ]]; then echo "This Mac already has Tandem $V."; else
  gh release download v$V --pattern "Tandem-Mac-Installer-$V.pkg" --dir $W
  pkgutil --expand-full $W/*.pkg $W/x
  codesign --verify --strict -R="identifier app.tandem.mac and certificate leaf = H\"$(<mac/signing.sha1)\"" $W/x/part.pkg/Payload/Tandem.app || { echo "This installer was not made with Tandem's signature. Nothing was installed."; exit 1; }
  installer -pkg $W/*.pkg -target CurrentUserHomeDirectory > $W/log || { cat $W/log; echo "If Tandem is asking something, answer it and run this again."; exit 1; }
  echo "Tandem $V is installed on this Mac${have:+, up from $have}. If macOS asks about its key, choose Always Allow."
fi
gh release download v$V --pattern "Tandem-Android-$V.apk" --dir dist --clobber; open -R dist/Tandem-Android-$V.apk
echo "For the phone: drop Tandem-Android-$V.apk on the Tandem icon, then open it on the phone."
rm -r $W
