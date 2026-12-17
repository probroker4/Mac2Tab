#!/bin/sh
# Creates a self-signed code signing certificate for Mac2Tab, once per Mac.
#
#   mac/scripts/signing-identity.sh
#
# macOS ties the Screen Recording and Accessibility permissions to the app's
# signature. Without a stable certificate every rebuild looks like a new app
# and the permissions have to be granted again. bundle.sh uses this
# certificate automatically once it exists.
#
# The certificate lives in its own keychain, unlocked with a random password
# stored next to it (readable only by you), so your login keychain is not
# touched apart from being listed alongside it.
set -eu

dir="$HOME/Library/Application Support/Mac2Tab"
keychain="$dir/signing.keychain-db"
password_file="$dir/signing.password"

if [ -f "$keychain" ]; then
  echo "A Mac2Tab signing certificate already exists in $keychain"
  exit 0
fi

mkdir -p "$dir"
chmod 700 "$dir"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

umask 077
/usr/bin/openssl rand -hex 24 > "$password_file"
password="$(cat "$password_file")"

cat > "$work/cert.cnf" <<'CNF'
[req]
distinguished_name = dn
x509_extensions = v3
prompt = no
[dn]
CN = Mac2Tab Local Signing
[v3]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF

/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -keyout "$work/key.pem" -out "$work/cert.pem" -config "$work/cert.cnf" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" \
  -out "$work/identity.p12" -passout "pass:$password" -name "Mac2Tab Local Signing"

security create-keychain -p "$password" "$keychain"
security set-keychain-settings "$keychain"
security unlock-keychain -p "$password" "$keychain"
security import "$work/identity.p12" -k "$keychain" -P "$password" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" >/dev/null

# codesign only finds identities in keychains on the search list.
existing="$(security list-keychains -d user | sed -e 's/^ *"//' -e 's/"$//')"
# shellcheck disable=SC2086
IFS='
'
security list-keychains -d user -s $existing "$keychain"

echo "Created the Mac2Tab signing certificate in $keychain"
echo "Run mac/scripts/bundle.sh to build a signed Mac2Tab.app."
