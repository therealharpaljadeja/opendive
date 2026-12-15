#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-release}"
BUILD_DIR="$ROOT_DIR/.build/$CONFIG"
APP_BUNDLE="$ROOT_DIR/dist/OpenDive.app"

echo "Building OpenDive ($CONFIG)..."
cd "$ROOT_DIR"
swift build -c "$CONFIG" --product OpenDive

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources/Fonts"

cp "$BUILD_DIR/OpenDive" "$APP_BUNDLE/Contents/MacOS/OpenDive"
cp "$ROOT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$ROOT_DIR/Resources/Fonts/"*.ttf "$APP_BUNDLE/Contents/Resources/Fonts/"

# Prefer an Apple Development identity if the user has one; otherwise create and
# reuse a persistent local self-signed certificate in ~/.config/opendive/signing.keychain-db.
# This keeps the designated requirement (bundle ID + leaf cert hash) identical across
# rebuilds so macOS TCC preserves Screen Recording / Accessibility / Mic permissions.
SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 'Apple Development' | awk -F'"' '{print $2}' || true)"

if [ -n "$SIGN_ID" ]; then
  echo "Signing with: $SIGN_ID"
  codesign --force --deep --sign "$SIGN_ID" "$APP_BUNDLE"
else
  SIGN_DIR="$HOME/.config/opendive"
  KC="$SIGN_DIR/signing.keychain-db"
  KC_PASS="opendive-local-signing"
  CERT_NAME="OpenDive Local Dev"
  mkdir -p "$SIGN_DIR"
  chmod 700 "$SIGN_DIR"

  if [ ! -f "$KC" ]; then
    echo "Creating persistent local signing identity (one-time)..."
    TMP_SIGN="$(mktemp -d)"
    trap 'rm -rf "$TMP_SIGN"' EXIT
    cat > "$TMP_SIGN/cert.cfg" <<'EOF'
[ req ]
default_bits       = 2048
distinguished_name = req_dn
x509_extensions    = codesign_ext
prompt             = no

[ req_dn ]
CN = OpenDive Local Dev

[ codesign_ext ]
keyUsage         = digitalSignature
extendedKeyUsage = codeSigning
basicConstraints = CA:FALSE
EOF
    openssl req -x509 -newkey rsa:2048 -nodes \
      -keyout "$TMP_SIGN/key.pem" -out "$TMP_SIGN/cert.pem" \
      -days 3650 -config "$TMP_SIGN/cert.cfg" 2>/dev/null
    openssl pkcs12 -export -legacy -out "$TMP_SIGN/ident.p12" \
      -inkey "$TMP_SIGN/key.pem" -in "$TMP_SIGN/cert.pem" \
      -passout "pass:$KC_PASS" 2>/dev/null \
    || openssl pkcs12 -export -out "$TMP_SIGN/ident.p12" \
      -inkey "$TMP_SIGN/key.pem" -in "$TMP_SIGN/cert.pem" \
      -passout "pass:$KC_PASS" 2>/dev/null

    security create-keychain -p "$KC_PASS" "$KC"
    chmod 600 "$KC"
    security set-keychain-settings "$KC"
    security unlock-keychain -p "$KC_PASS" "$KC"
    security import "$TMP_SIGN/ident.p12" -k "$KC" -P "$KC_PASS" -T /usr/bin/codesign >/dev/null
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KC_PASS" "$KC" >/dev/null
    rm -rf "$TMP_SIGN"
  fi

  ORIG_KCS=()
  while IFS= read -r line; do
    cleaned="$(echo "$line" | sed -e 's/^[[:space:]]*"//' -e 's/"[[:space:]]*$//')"
    [ -n "$cleaned" ] && ORIG_KCS+=("$cleaned")
  done < <(security list-keychains -d user)

  restore_keychains() {
    if [ "${#ORIG_KCS[@]}" -gt 0 ]; then
      security list-keychains -d user -s "${ORIG_KCS[@]}" >/dev/null 2>&1 || true
    fi
  }
  trap restore_keychains EXIT

  security unlock-keychain -p "$KC_PASS" "$KC"
  security list-keychains -d user -s "${ORIG_KCS[@]}" "$KC"
  CERT_HASH="$(security find-identity -p codesigning "$KC" | grep "$CERT_NAME" | head -n1 | awk '{print $2}' || true)"

  if [ -n "$CERT_HASH" ]; then
    echo "Signing with persistent local cert: $CERT_NAME ($CERT_HASH)"
    codesign --keychain "$KC" --force --deep --sign "$CERT_HASH" "$APP_BUNDLE"
  else
    echo "Warning: falling back to ad-hoc signing"
    codesign --force --deep --sign - "$APP_BUNDLE"
  fi
  restore_keychains
  trap - EXIT
fi

echo "Built: $APP_BUNDLE"
