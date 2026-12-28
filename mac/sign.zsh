# sign <app>: signs with the certificate from make-signing.sh. Without it (a fresh copy of the project), signs without one.
sign() {
  local here=${${(%):-%x}:A:h} id=- extra=()
  if [[ -f $here/signing.keychain-db ]]; then
    security -i <<< "unlock-keychain -p $(<$here/signing.password) \"$here/signing.keychain-db\"" > /dev/null
    id=$(<$here/signing.sha1); extra=(--keychain $here/signing.keychain-db)
  fi
  codesign --force --sign $id $extra --options runtime --entitlements $here/Tandem.entitlements "$1" 2>&1 | { grep -v 'replacing existing signature' || true; }
  codesign --verify --strict "$1"
}
