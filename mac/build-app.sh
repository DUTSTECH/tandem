#!/bin/zsh
# Builds dist/Tandem.app. `build-app.sh test` builds a separate test app with hooks instead.
set -e -o pipefail; cd "${0:a:h}"
if [[ $1 == test ]]; then ID=app.tandem.mac.test; APP=.build/TandemTest.app; ARGS=(--scratch-path .build/hooks -Xswiftc -DTESTHOOKS); else ID=app.tandem.mac; APP=../dist/Tandem.app; ARGS=(); fi
swift build -c release --product Tandem $ARGS 2>&1 | grep -E 'error|Build comp' | sed 's/.*Sources/Sources/'
BIN=$(swift build -c release --product Tandem $ARGS --show-bin-path)/Tandem
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Tandem"; cp Info.plist "$APP/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string $ID "$APP/Contents/Info.plist"
[[ $1 == test ]] && plutil -replace CFBundleName -string "Tandem TEST" "$APP/Contents/Info.plist"
[[ -f .build/Tandem.icns ]] || { swift icon.swift .build/Tandem.iconset && iconutil -c icns .build/Tandem.iconset -o .build/Tandem.icns; }
cp .build/Tandem.icns "$APP/Contents/Resources/"
# The keychain guards the old test build's key from the new one, so drop it.
[[ $1 == test ]] && { security delete-generic-password -s app.tandem.mac.test >/dev/null 2>&1 || true; }
codesign --force --sign - --options runtime --entitlements Tandem.entitlements "$APP"
codesign --verify --strict "$APP" && echo "signed $APP"
