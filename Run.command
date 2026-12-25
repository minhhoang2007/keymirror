#!/bin/bash
# Builds KeyMirror if the source changed, then opens it.
cd "$(dirname "$0")"
APP="$HOME/Applications/KeyMirror.app"
if [ ! -x "$APP/Contents/MacOS/KeyMirror" ] || [ -n "$(find app helper build.sh -path helper/target -prune -o -type f -newer "$APP/Contents/MacOS/KeyMirror" -print 2>/dev/null)" ]; then
  ./build.sh 2>&1 | tee build.log
  [ "${PIPESTATUS[0]}" = 0 ] || { echo "build failed" | tee -a build.log; exit 1; }
fi
open "$APP"
