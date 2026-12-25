#!/bin/bash
# Waits for the first key pressed in the app, then records the screen for about 15 seconds.
cd "$(dirname "$0")"
LAG="$HOME/Library/Logs/KeyMirror/lag.log"
mkdir -p clips
OUT="clips/clip-$(date +%H%M%S).mov"
open "$HOME/Applications/Tapper.app"
echo "Ready. Recording starts with your first key in the app."
BEFORE=$(stat -f %m "$LAG" 2>/dev/null || echo 0)
NOW=$BEFORE
for i in $(seq 1 1200); do
  NOW=$(stat -f %m "$LAG" 2>/dev/null || echo 0)
  [ "$NOW" != "$BEFORE" ] && break
  sleep 0.1
done
if [ "$NOW" = "$BEFORE" ]; then echo "No key in two minutes. Run this again."; exit 1; fi
echo "Recording..."
screencapture -v -V 16 -x "$OUT"
if [ -s "$OUT" ]; then
  echo "Saved $OUT"
else
  echo "Nothing was recorded. Allow Terminal in System Settings > Privacy & Security > Screen Recording, then run this again."
fi
