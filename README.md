# KeyMirror

Key mapping for Liên Quân Mobile (Arena of Valor) on iPhone, played from a Mac keyboard and trackpad over a USB cable. Keys become touches on the phone, up to five at once.

## Requirements

- Apple silicon Mac with macOS 15 or later
- Xcode 26 or later, opened once with the phone connected
- Rust (`brew install rustup`, then `rustup default stable`)
- iPhone with iOS 27 or later and Developer Mode on
- A USB cable that carries data

## Run

1. Connect the iPhone, unlock it and tap Trust.
2. Double-click `Run.command`, or run `./build.sh` and open the app from `~/Applications`.
3. Allow Input Monitoring when macOS asks. Without it the app still works, with slower keys.

## Default keys

| Keys | Action |
| --- | --- |
| W A S D | Move |
| Q E R F | Skills |
| Space U O | Attacks |
| Trackpad or I J K L | Aim a skill |
| Tab | Switch between trackpad aim and the game's own aim |
| C | Cancel a skill |
| 1 2 3 H B | Other buttons |

Cmd+E edits the controls. Cmd+K opens the trackpad settings.

## Limits

- The touch service belongs to Apple's developer tools and can change with an iOS or Xcode update.
- The aim marker is fitted to one camera height and a 19.5:9 screen.
- Some games do not allow key mapping. Check the rules first.

## Credits

Based on [Tapper](https://github.com/hemkum/iphone-tapper) by hemkum. MIT license.
