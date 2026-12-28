#!/bin/zsh
# Makes the certificate that signs every version of the Mac app, once. With the same signature each time, macOS keeps the app's
# permissions and its login item after an update. The keychain still asks once per update, and macOS still calls the developer
# unverified: only an Apple certificate changes that, and it would put a person's name and email address in every copy.
# It lives in its own small keychain next to this script. Both files are private and stay out of git. No trust setting is changed.
set -e -o pipefail; cd "${0:a:h}"; umask 077
[[ -e signing.keychain-db || -e signing.password ]] && { echo "Already made."; exit 0; }
W=$(mktemp -d); pw=$(openssl rand -hex 24); print -r -- $pw > $W/pw
cat > $W/c.cnf <<'CNF'
[req]
distinguished_name=d
x509_extensions=e
prompt=no
[d]
CN=Tandem
[e]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
CNF
openssl req -x509 -newkey rsa:3072 -sha256 -nodes -days 7300 -config $W/c.cnf -keyout $W/k.pem -out $W/c.pem 2>/dev/null
openssl pkcs12 -export -inkey $W/k.pem -in $W/c.pem -out $W/c.p12 -passout file:$W/pw
K=$PWD/signing.keychain-db
security -i > /dev/null <<CMDS
create-keychain -p $pw "$K"
set-keychain-settings "$K"
unlock-keychain -p $pw "$K"
import $W/c.p12 -k "$K" -P $pw -T /usr/bin/codesign
set-key-partition-list -S apple-tool:,apple: -s -k $pw "$K"
CMDS
cp $W/pw signing.password
openssl x509 -in $W/c.pem -outform der | shasum | cut -d' ' -f1 > signing.sha1   # public, and checked before every release
rm -r $W; echo "made certificate $(<signing.sha1)"
