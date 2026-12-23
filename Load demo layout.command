#!/bin/bash
# Writes a sample profile for KeyMirror and restarts it.
DIR="$HOME/Library/Application Support/KeyMirror"
mkdir -p "$DIR"
cat > "$DIR/config.json" <<'JSON'
{
  "current" : 1,
  "showLabels" : true,
  "profiles" : [
    { "name" : "Default", "bindings" : [] },
    { "name" : "Sample", "bindings" : [
      { "id" : "11111111-1111-1111-1111-111111111111", "kind" : "tap", "keyCode" : 35, "label" : "P",
        "x" : 0.606, "y" : 0.484, "x2" : 0, "y2" : 0, "r" : 0.12 },
      { "id" : "22222222-2222-2222-2222-222222222222", "kind" : "swipe", "keyCode" : 4, "label" : "H",
        "x" : 0.5, "y" : 0.985, "x2" : 0.5, "y2" : 0.6, "r" : 0.12 },
      { "id" : "33333333-3333-3333-3333-333333333333", "kind" : "joystick", "keyCode" : -1, "label" : "WASD",
        "x" : 0.27, "y" : 0.77, "x2" : 0, "y2" : 0, "r" : 0.14 },
      { "id" : "44444444-4444-4444-4444-444444444444", "kind" : "tap", "keyCode" : 49, "label" : "Space",
        "x" : 0.78, "y" : 0.8, "x2" : 0, "y2" : 0, "r" : 0.12 },
      { "id" : "55555555-5555-5555-5555-555555555555", "kind" : "tap", "keyCode" : 12, "label" : "Q",
        "x" : 0.62, "y" : 0.72, "x2" : 0, "y2" : 0, "r" : 0.12 },
      { "id" : "66666666-6666-6666-6666-666666666666", "kind" : "tap", "keyCode" : 14, "label" : "E",
        "x" : 0.88, "y" : 0.66, "x2" : 0, "y2" : 0, "r" : 0.12 }
    ] }
  ]
}
JSON
pkill -x KeyMirror
sleep 0.5
open "$HOME/Applications/KeyMirror.app"
echo "Sample layout loaded."
