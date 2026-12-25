#!/bin/bash
# Build KeyMirror.app into ~/Applications
set -e
cd "$(dirname "$0")"
APP="$HOME/Applications/KeyMirror.app"
mkdir -p build
swiftc -O main.swift -o build/KeyMirror -framework Cocoa -framework ApplicationServices -framework ScreenCaptureKit
pkill -x KeyMirror 2>/dev/null || true
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp build/KeyMirror "$APP/Contents/MacOS/KeyMirror"
cp Info.plist "$APP/Contents/Info.plist"

# Sign with an Apple Development certificate if there is one, so the
# Accessibility permission survives rebuilds. Otherwise sign ad-hoc.
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 "Apple Development" | sed -E 's/.*"(.*)"/\1/' || true)
if [ -n "$IDENTITY" ]; then
  echo "Signing with: $IDENTITY"
  codesign --force --sign "$IDENTITY" "$APP"
else
  echo "Signing ad-hoc (re-enable Accessibility after each rebuild)"
  codesign --force --sign - "$APP"
fi
echo "Built $APP"
