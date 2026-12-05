# Tonal

A lightweight menu bar EQ for macOS 26+. Built for Sony WH-1000XM4 and AirPods.

- Turns on by itself when your headphones are playing, and steps aside during calls (Zoom, Meet, Teams, FaceTime…)
- Presets, Bass and Treble sliders, and a 10-band Fine-tune mode with your own saved presets
- Live spectrum, per-device settings, and automatic headroom so boosts never clip
- No virtual audio driver: uses Core Audio process taps, at about 0.3% of one CPU core

## Shortcuts

`⌃⌥⌘E` on/off · `⌃⌥⌘O` open · `⌃⌥⌘↑` / `⌃⌥⌘↓` bass · `⌃⌥⌘P` next preset

## Build

Needs only the Xcode Command Line Tools:

```bash
./build.sh install
```

This installs `Tonal.app` into `~/Applications` and launches it. Allow **System Audio Recording** when asked.

Tip: create a self-signed code signing certificate named `Tonal Local Signing` in your login keychain and `build.sh` will sign with it. That keeps the permission across rebuilds; without it, macOS asks again after every build.

## Releases

Every push to `main` is built and signed by GitHub Actions and published to [GitHub Releases](https://github.com/matejgerek/tonal/releases).
The app is installed and kept up to date through [Hub](https://github.com/matejgerek/hub).
