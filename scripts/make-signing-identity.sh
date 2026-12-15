#!/usr/bin/env bash
# Creates a self-signed code-signing identity in the login keychain, for local builds.
#
#   scripts/make-signing-identity.sh
#
# Ad hoc signing ties the app's identity to the hash of each build, so macOS asks again
# for Keychain access and removable-volume access after every rebuild. Signing with a
# fixed certificate keeps the app's identity the same across builds, and the answers stick.
#
# The certificate is not trusted system-wide and needs no admin password; it only works
# on this Mac. For apps given to other people use a Developer ID instead.
set -euo pipefail

NAME="${CODESIGN_IDENTITY_NAME:-Disc to Plex Local Signing}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1; then
  echo "\"$NAME\" already exists in the login keychain."
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cat > "$WORK/cert.cnf" <<CNF
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CNF

openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -sha256 \
  -config "$WORK/cert.cnf" -keyout "$WORK/key.pem" -out "$WORK/cert.pem" 2>/dev/null
PASS="$(openssl rand -hex 16)"
openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
  -name "$NAME" -passout "pass:$PASS" -out "$WORK/identity.p12"
# -T lets codesign use the key without asking each time.
security import "$WORK/identity.p12" -k "$KEYCHAIN" -P "$PASS" -T /usr/bin/codesign >/dev/null
echo "Created \"$NAME\" in the login keychain. scripts/make-app.sh now signs with it."
