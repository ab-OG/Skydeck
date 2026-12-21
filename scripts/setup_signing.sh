#!/bin/zsh
# Creates a local, self-signed code-signing identity in its own keychain:
#   ~/Library/Keychains/skydeck-signing.keychain-db
#
# Why: macOS ties Screen Recording / Accessibility (TCC) and Keychain access
# to the app's code signature. An ad-hoc signature ("-") changes its cdhash on
# every rebuild, so every update resets those grants. A certificate-backed
# signature has a stable designated requirement (bundle ID + certificate leaf),
# so permissions and the saved API key survive future rebuilds.
#
# The certificate is trusted for code signing in the *user* trust settings
# (not as a system root). TCC needs that trust to match the app's stored
# requirement across rebuilds; without it macOS reports Screen Recording and
# Accessibility as missing even when their switches are on. Adding the trust
# setting may ask for Touch ID / your password once.
#
# Usage: scripts/setup_signing.sh
set -euo pipefail

KC="$HOME/Library/Keychains/skydeck-signing.keychain-db"
IDENTITY="Skydeck Local Signing"
PASSWORD="skydeck"

# Makes sure the certificate is trusted for code signing (idempotent).
ensure_trust() {
  local pem="$1"
  if security verify-cert -c "$pem" -p codeSign >/dev/null 2>&1; then
    echo "Signing certificate is already trusted for code signing."
    return 0
  fi
  echo "Trusting “$IDENTITY” for code signing (Touch ID / password may be requested once)…"
  security add-trusted-cert -p codeSign -r trustRoot "$pem"
  if security verify-cert -c "$pem" -p codeSign >/dev/null 2>&1; then
    echo "Signing certificate trusted for code signing."
  else
    echo "warning: could not add the trust setting automatically." >&2
    echo "Open Keychain Access → login → Certificates → “$IDENTITY” → Trust → Code Signing: Always Trust." >&2
  fi
}

if [[ -f "$KC" ]] && security find-identity "$KC" 2>/dev/null | grep -q "$IDENTITY"; then
  echo "Signing identity “$IDENTITY” already exists in $KC"
  if security find-certificate -c "$IDENTITY" -p "$KC" >/tmp/skydeck-signing-cert.$$ 2>/dev/null; then
    ensure_trust "/tmp/skydeck-signing-cert.$$"
    rm -f "/tmp/skydeck-signing-cert.$$"
  fi
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/openssl.cnf" <<'EOF'
[ req ]
distinguished_name = dn
x509_extensions = v3_codesign
prompt = no
[ dn ]
CN = Skydeck Local Signing
[ v3_codesign ]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = codeSigning
EOF

openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$WORK/key.pem" -out "$WORK/cert.pem" \
  -days 3650 -config "$WORK/openssl.cnf" >/dev/null 2>&1
openssl pkcs12 -export \
  -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
  -out "$WORK/id.p12" -name "$IDENTITY" \
  -passout pass:"$PASSWORD" >/dev/null 2>&1

security delete-keychain "$KC" 2>/dev/null || true
security create-keychain -p "$PASSWORD" "$KC"
security unlock-keychain -p "$PASSWORD" "$KC"
security import "$WORK/id.p12" -k "$KC" -P "$PASSWORD" \
  -T /usr/bin/codesign -T /usr/bin/security -A >/dev/null
security set-key-partition-list \
  -S apple-tool:,apple:,codesign: -s -k "$PASSWORD" "$KC" >/dev/null 2>&1 || true

if security find-identity "$KC" 2>/dev/null | grep -q "$IDENTITY"; then
  echo "Created signing identity “$IDENTITY” in $KC"
  ensure_trust "$WORK/cert.pem"
  echo "scripts/package_app.sh will use it automatically."
else
  echo "error: failed to create the signing identity" >&2
  exit 1
fi
