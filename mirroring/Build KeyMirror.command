#!/bin/bash
cd "$(dirname "$0")"
bash build.sh 2>&1 | tee build.log
echo "EXIT=${PIPESTATUS[0]}" >> build.log
open "$HOME/Applications/KeyMirror.app"
