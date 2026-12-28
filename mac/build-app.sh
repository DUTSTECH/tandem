#!/bin/zsh
# Builds dist/Tandem.app. `build-app.sh test` builds a separate test app with hooks instead.
set -e -o pipefail; cd "${0:a:h}"; . ./sign.zsh
if [[ $1 == test ]]; then ID=app.tandem.mac.test; APP=.build/TandemTest.app; ARGS=(--scratch-path .build/hooks -Xswiftc -DTESTHOOKS); else ID=app.tandem.mac; APP=../dist/Tandem.app; ARGS=(); fi
swift build -c release --product Tandem $ARGS 2>&1 | grep -E 'error|Build comp' | sed 's/.*Sources/Sources/'
BIN=$(swift build -c release --product Tandem $ARGS --show-bin-path)/Tandem
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Tandem"; strip -S -x "$APP/Contents/MacOS/Tandem" 2>/dev/null   # debug details hold this Mac's user name
cp Info.plist "$APP/Contents/Info.plist"
VERSION=($(../version.sh)); plutil -replace CFBundleShortVersionString -string $VERSION[1] "$APP/Contents/Info.plist"; plutil -replace CFBundleVersion -string $VERSION[2] "$APP/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string $ID "$APP/Contents/Info.plist"
[[ $1 == test ]] && plutil -replace CFBundleName -string "Tandem TEST" "$APP/Contents/Info.plist"
[[ -f .build/Tandem.icns ]] || { swift icon.swift .build/Tandem.iconset && iconutil -c icns .build/Tandem.iconset -o .build/Tandem.icns; }
cp .build/Tandem.icns "$APP/Contents/Resources/"
sign "$APP" && echo "signed $APP"
[[ $1 == test ]] && "$APP/Contents/MacOS/Tandem" --clean-up || true   # start unpaired
