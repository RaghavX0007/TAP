#!/bin/zsh
# One-time: creates a local, self-signed code-signing identity in the login
# keychain, so every rebuilt mac-knock keeps the macOS permissions you grant
# (with ad-hoc signing, macOS forgets them after each update).
# The private key never leaves this Mac; the
# temporary files live in build/cert-tmp and are deleted at the end.
# Uses Apple's /usr/bin/openssl (LibreSSL): its .p12 files are ones `security` can import.
set -euo pipefail
cd "${0:A:h}/.."
NAME="mac-knock local signing"

if security find-certificate -c "$NAME" >/dev/null 2>&1; then
  echo "Already exists: $NAME"
  exit 0
fi

TMP=build/cert-tmp
rm -rf "$TMP"; mkdir -p "$TMP"; chmod 700 "$TMP"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/cfg" <<EOF
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF

/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cfg" \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
PASS=$(/usr/bin/openssl rand -hex 16)
/usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" \
  -out "$TMP/id.p12" -passout "pass:$PASS"
# -T lets codesign use the key.
security import "$TMP/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P "$PASS" -T /usr/bin/codesign
echo "Created: $NAME"
security find-identity -p codesigning | grep "$NAME" || true
