# stylus

Turn a MacBook Force Touch trackpad into a pressure-sensitive pen tablet — no
driver, no virtual HID, one Swift file.

When **pen mode** is on, the screen dims except for a rectangle that maps to the
trackpad. A single finger in that rectangle draws as a tablet pen with pressure
(contact area is used as the pressure proxy). Apps that accept macOS tablet
events (verified in Krita) see real pen input.

> Status: working spike. One source file (`main.swift`), main display only,
> a few hardcoded knobs.

## Requirements

- Apple Silicon Mac with a Force Touch trackpad, macOS (built/tested on macOS 26).
- Swift toolchain (`swiftc`, from Xcode or the Command Line Tools).

## Build

```bash
./build.sh        # chmod +x build.sh first if needed
```

This produces `Stylus.app` — a menu bar (`LSUIElement`) app bundle, ad-hoc
signed so its permission grants stick across rebuilds.

## Permissions

On first run, grant both, then quit and relaunch:

1. **Accessibility** — System Settings → Privacy & Security → Accessibility
2. **Input Monitoring** — System Settings → Privacy & Security → Input Monitoring

Allow `Stylus.app` (or the terminal that launches it). The tool also installs
an event tap, which uses the same Accessibility grant.

## Run

```bash
open Stylus.app                      # launches as a menu bar app
./Stylus.app/Contents/MacOS/Stylus   # or run directly to keep the terminal HUD
```

It runs as a background (accessory) process — no Dock icon, but a pencil-tip
icon appears in the **menu bar** with a **Pen Mode** toggle (its checkmark
tracks the current state) and **Quit**. A live HUD also prints `x`, `y`,
`pressure`, and `inProximity` in the terminal. Quit from the menu or with `Ctrl-C`.

## Use

| Action | Gesture |
|--------|---------|
| Toggle pen mode on/off | **⌃⌥⌘P**, or the menu bar **Pen Mode** item |
| Draw | One finger inside the lit rectangle |
| Move the drawing area | Drag with **three fingers** |
| Turn pen mode off | Tap the **⊗** button in the top-left corner of the area |

While pen mode is on, the trackpad is the pen — so macOS's own click-drag
(including "Three Finger Drag") is suppressed inside the app so it can't paint
stray lines. Turn pen mode off and the trackpad behaves normally again.

## Tuning

Knobs live at the top of `main.swift` (each marked with a `ponytail:` comment):

- `palmMajorAxisThreshold` — contacts wider than this are rejected as palm/forearm.
  Calibrate with `STYLUS_TOUCHLOG=1 ./stylus-spike` (logs per-contact size/major).
- `trackpadAspect` — trackpad → drawing-area aspect ratio (~1.6:1 on Force Touch).
- Pressure is contact **area**, not true force — strokes respond to how flat your
  finger is. The `* 0.5` scale in the touch callback adjusts sensitivity.

## Known limits

- Main display only; trackpad→screen mapping is hardcoded, no calibration UI.
- Pressure support is per-app (Krita works; Photoshop/Clip Studio untested).
- Reverse-engineered private `MultitouchSupport` API — may break across macOS versions.
