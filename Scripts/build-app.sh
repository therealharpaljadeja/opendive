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

SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 'Apple Development' | awk -F'"' '{print $2}' || true)"
if [ -n "$SIGN_ID" ]; then
  echo "Signing with: $SIGN_ID"
  codesign --force --deep --sign "$SIGN_ID" "$APP_BUNDLE" 2>/dev/null || codesign --force --deep --sign - "$APP_BUNDLE" 2>/dev/null || true
else
  codesign --force --deep --sign - "$APP_BUNDLE" 2>/dev/null || true
fi

echo "Built: $APP_BUNDLE"
