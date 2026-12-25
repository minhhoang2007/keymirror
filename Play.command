#!/bin/bash
# Builds the app if the source changed, checks the cable, then opens the app.
cd "$(dirname "$0")"
APP="$HOME/Applications/Tapper.app"
DATA="$HOME/Library/Application Support/Tapper"
{
  date
  BIN="$APP/Contents/MacOS/Tapper"
  if [ ! -x "$BIN" ] || [ -n "$(find app helper/src helper/Cargo.toml helper/tapper-helper build.sh -type f -newer "$BIN" 2>/dev/null)" ]; then
    ./build.sh || { echo "BUILD FAILED"; exit 1; }
  fi
  pkill -x Tapper && sleep 1
  if [ ! -f "$DATA/config.json" ]; then
    mkdir -p "$DATA/profiles"
    cp app/config.json "$DATA/config.json"
    cp "app/Lien Quan.json" "$DATA/profiles/"
  fi
  echo "Checking the iPhone..."
  "$APP/Contents/MacOS/tapper-helper" --no-video --rtt 50 </dev/null 2>&1 &
  P=$!
  ( sleep 30; kill $P 2>/dev/null ) &
  disown
  wait $P
  echo "HELPER_EXIT=$?"
  open "$APP"
  echo "DONE"
} 2>&1 | tee play.log
