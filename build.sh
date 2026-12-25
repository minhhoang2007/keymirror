#!/bin/bash
# Builds KeyMirror.app into ~/Applications. Pass a folder to put it somewhere else.
set -eo pipefail
cd "$(dirname "$0")"
APP="${1:-$HOME/Applications}/KeyMirror.app"
BIN="$APP/Contents/MacOS"

command -v swiftc >/dev/null || { echo "error: swiftc not found. Install Xcode and open it once."; exit 1; }

# The helper that talks to the iPhone. Built from source when Rust is there, else a copy built before.
export PATH="/opt/homebrew/opt/rustup/bin:$HOME/.cargo/bin:$PATH"
if command -v cargo >/dev/null; then
  cargo build --locked --release --manifest-path helper/Cargo.toml
  HELPER=helper/target/release/keymirror-helper
elif [ -f helper/keymirror-helper ]; then
  HELPER=helper/keymirror-helper
else
  echo "error: Rust not found. Run: brew install rustup && rustup default stable"
  exit 1
fi

# Compile next to the app first, so a failed build never leaves a broken app or silently keeps the old one.
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
swiftc -O -swift-version 5 -target arm64-apple-macos15.0 -o "$OUT/KeyMirror" app/*.swift
RESULT=$("$OUT/KeyMirror" --selftest)
echo "self-test: $RESULT"
[ "$RESULT" = ok ] || exit 1

pkill -x KeyMirror && sleep 1 || true
mkdir -p "$BIN" "$APP/Contents/Resources"
rm -f "$BIN/KeyMirror" "$BIN/keymirror-helper"
cp "$OUT/KeyMirror" "$BIN/KeyMirror"
cp "$HELPER" "$BIN/keymirror-helper"
chmod +x "$BIN/keymirror-helper"
cp app/AppIcon.icns app/default.json LICENSE "$APP/Contents/Resources/"
cp app/Info.plist "$APP/Contents/Info.plist"

# A steady signature keeps the permissions between builds. Without a certificate macOS asks again each time.
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 "Apple Development" | sed -E 's/.*"(.*)"/\1/' || true)
codesign --force --sign "${IDENTITY:--}" "$BIN/keymirror-helper" 2>/dev/null
codesign --force --sign "${IDENTITY:--}" "$APP" 2>/dev/null
echo "built $APP"
