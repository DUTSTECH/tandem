#!/bin/zsh
# Packs the app from build-app.sh into an installer and an uninstaller in dist/. `build-installer.sh test` packs the copy
# that test-installer.sh makes, under its own name and identifier, so that trying the packages cannot touch the real Tandem.
set -e -o pipefail; cd "${0:a:h}"
if [[ $1 == test ]]; then ID=app.tandem.mac.trial; NAME="Tandem Trial"; APP=.build/trial.app; OUT=.build/packages; else ID=app.tandem.mac; NAME=Tandem; APP=../dist/Tandem.app; OUT=../dist; fi
VERSION=$(defaults read "$PWD/$APP/Contents/Info.plist" CFBundleShortVersionString); BUILD=$(defaults read "$PWD/$APP/Contents/Info.plist" CFBundleVersion)
W=$(mktemp -d); mkdir -p "$OUT" $W/{root,install,uninstall,pages}
fill() { sed -e "s/@ID@/$ID/g" -e "s/@NAME@/$NAME/g" -e "s/@VERSION@/$VERSION/g" -e "s/@TITLE@/$TITLE/g" -e "s/@KIND@/$KIND/g" -e "s/@PKG@/$PKG/g" "$1" > "$2"; }
pack() {   # $OUT/<file>, from $W/part.pkg
  for f in installer/$KIND-*.html; do fill $f $W/pages/${f:t}; done
  fill installer/distribution.xml $W/distribution.xml
  productbuild --quiet --distribution $W/distribution.xml --package-path $W --resources $W/pages $W/named.pkg
  # The file list inside a package names the user who made it, so make the list again without names.
  mkdir $W/$KIND.x; (cd $W/$KIND.x; xar -xf $W/named.pkg; xar -cf $W/$KIND.pkg --compression=none --prop-exclude=user --prop-exclude=group *)
  mv $W/$KIND.pkg "$OUT/$1"; echo "packed $OUT/$1"
}

KIND=install PKG=$ID.pkg TITLE="$NAME $VERSION"
ditto "$APP" "$W/root/$NAME.app"
for f in quit.zsh preinstall postinstall; do fill installer/$f $W/install/$f; done; chmod +x $W/install/*install
pkgbuild --quiet --analyze --root $W/root $W/parts.plist
# Without this, macOS updates any other copy it finds (such as dist/Tandem.app) instead of installing in Applications.
plutil -replace 0.BundleIsRelocatable -bool NO $W/parts.plist; plutil -replace 0.BundleIsVersionChecked -bool NO $W/parts.plist
pkgbuild --quiet --root $W/root --component-plist $W/parts.plist --scripts $W/install --install-location /Applications --identifier $PKG --version $BUILD $W/part.pkg
pack "${NAME// /-}-Mac-Installer-$VERSION.pkg"

KIND=uninstall PKG=$ID.uninstall TITLE="Uninstall $NAME"
fill installer/quit.zsh $W/uninstall/quit.zsh; fill installer/uninstall $W/uninstall/postinstall; chmod +x $W/uninstall/postinstall; ditto "$APP" $W/uninstall/app
pkgbuild --quiet --nopayload --scripts $W/uninstall --identifier $PKG --version $BUILD $W/part.pkg
pack "${NAME// /-}-Mac-Uninstaller-$VERSION.pkg"
