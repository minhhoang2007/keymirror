# KeyMirror

Keyboard and trackpad controls for an iPhone, over a USB cable. Keys become touches on the phone, up to five at once.

## Requirements

- Apple silicon Mac with macOS 15 or later
- Xcode 26 or later, opened once with the phone connected
- Rust (`brew install rustup`, then `rustup default stable`)
- iPhone with iOS 27 or later and Developer Mode on
- A USB cable that carries data

## Run

1. Connect the iPhone, unlock it and tap Trust.
2. Double-click `Play.command`. It builds the app into `~/Applications` and opens it.
3. Allow Input Monitoring when macOS asks. Without it the app still works, with slower keys.

## Default keys

| Keys | Action |
| --- | --- |
| W A S D | Move |
| Q E R, F | Skills |
| Space, U, O | Attacks |
| Trackpad or I J K L | Aim a skill |
| C | Cancel a skill |
| 1 2 3, H, B | Other buttons |

Cmd+E moves the controls. Cmd+K opens the trackpad settings.

## Folders

- `app`: the Mac app
- `helper`: the program that sends touches to the phone
- `mirroring`: an older version that works through iPhone Mirroring, one touch at a time

## Known limits

- The phone side uses Apple developer services that can change with an iOS or Xcode update.
- Trackpad aiming reads a private macOS library. If it goes away, aiming falls back to normal pointer movement.
- The aim marker is fitted to one camera height and a 19.5:9 screen.
- Some games do not allow key mapping. Check their rules first.

## Credits

The app and helper are based on [Tapper](https://github.com/hemkum/iphone-tapper) by hemkum, MIT license.
