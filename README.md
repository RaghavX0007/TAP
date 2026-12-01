# MAC-KNOCK

Knock on your MacBook to make things happen. A tiny menu-bar app that reads the motion
sensor built into Apple Silicon MacBooks and turns knocks into actions: play/pause, mute,
screenshots, lock screen, switching desktops and more.

- **Single, double and triple knocks**, each with its own action.
- **Two places, six gestures:** knocks *near the trackpad* (palm rest, or the desk right
  next to the laptop) and knocks *on the lid* are told apart by the direction they push the
  laptop, so each place has its own single/double/triple.
- **Sensitivity per place** (Low / Medium / High).
- **Ignores everyday movement:** typing, trackpad taps, lifting or sliding the laptop, and
  tilting the screen.
- Native Swift, no dependencies, no Xcode project. Builds with the Command Line Tools.

Tested on a MacBook Air (M5) with macOS 27. The sensor is undocumented, so other models or
future macOS versions may behave differently.

## Actions

Play / Pause · Mute / Unmute · Volume up / down · Copy · Paste · Screenshot (whole screen,
selected area, a window, to clipboard, or the screenshot toolbar) · Lock screen · Next /
previous desktop.

Keyboard-style actions (copy, paste, screenshots, desktops) need the **Accessibility**
permission. Play/pause, mute, volume and lock screen need no permission.

## Build and install

Requirements: an Apple Silicon MacBook, and the Command Line Tools (`xcode-select --install`).

```sh
# Optional, once: a local signing certificate so macOS keeps the Accessibility
# permission across rebuilds (otherwise each rebuild needs it granted again).
./stage2/make-signing-cert.sh

./app/build.sh                      # builds build/dev.noindex/mac-knock.app
ditto build/dev.noindex/mac-knock.app /Applications/mac-knock.app
open /Applications/mac-knock.app
```

An icon appears in the menu bar. From its menu you choose an action for each gesture,
set sensitivity, pause detection, start at login, and grant the keyboard permission
("Allow keyboard actions…", then switch mac-knock on under System Settings → Privacy &
Security → Accessibility).

Tips: knock with a knuckle beside the trackpad, or on the back of the lid **near the top**
(near the hinge the lid barely moves the sensor).

## How it works

1. **Sensor** (`app/Sources/MotionSensor.swift`): wakes the `AppleSPUHIDDriver` motion
   sensors and opens the accelerometer (`AppleSPUHIDDevice`, usage page 0xFF00, usage 3)
   through IOKit HID, about 800 readings a second. Each report holds x, y, z as
   little-endian Int32 ÷ 65536 = g. No root needed on the tested Mac.
2. **Detector** (`app/Sources/KnockDetector.swift`): finds sharp hits in the change between
   readings, then accepts a knock only if the laptop was still just before it and didn't tilt
   afterwards (that's what rules out lifting it). Knocks less than ~0.55 s apart form a group,
   and groups of 1–3 become single, double or triple. The share of the hit along the
   up-down axis decides the place: palm-rest and desk knocks push straight down, lid knocks
   push sideways.
3. **Actions** (`app/Sources/Actions.swift`): CoreAudio for mute and volume, MediaRemote for
   play/pause, the system lock call for lock screen, and synthetic key presses for the
   keyboard shortcuts.

## Tools for tuning

- Launch flags: `mac-knock --debug` logs every accepted and rejected hit with its
  measurements; `--record file.csv` saves the raw sensor readings; `--selftest` reads the
  sensor for 3 s without UI or actions.
- `build/replay file.csv`: replays a recording through the detector (built by
  `app/build.sh`). `app/Tools/replay/check.sh` is the regression check; it expects
  recordings made with the test scripts below in `build/`.
- `build/action-test`: runs one action by hand (`--list`, `--probe`).
- `stage1/` and `stage2/`: the sensor probe, voice-guided recording scripts
  (`knock-test.sh`, `lid-test.sh`, `place-test.sh`) and Python analysis scripts used to
  tune the detector.

## Credits

The steps for reading the accelerometer come from
[olvvier/apple-silicon-accelerometer](https://github.com/olvvier/apple-silicon-accelerometer)
(MIT). Everything here is written from scratch.

Independent project, not affiliated with Apple.

## License

MIT, see [LICENSE](LICENSE).
