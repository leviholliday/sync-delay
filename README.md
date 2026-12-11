<p align="center"><img src="docs/icon.png" width="128" alt="Sync Delay icon"></p>

<h1 align="center">Sync Delay</h1>

<p align="center"><a href="https://leviholliday.github.io/sync-delay/"><strong>Website</strong></a> · <a href="https://github.com/leviholliday/sync-delay/releases/latest">Download</a></p>

<p align="center">Play your Mac's audio through several speakers at once — and keep them in time.</p>

<p align="center"><img src="docs/screenshot.png" width="700" alt="Sync Delay window"></p>

## The problem

macOS can send audio to more than one output with a Multi-Output or Aggregate Device, but the outputs rarely arrive together. Bluetooth speakers typically lag the built-in speakers by 150–300 ms, which turns music into an echo.

Sync Delay fixes that by delaying the *faster* speakers until they line up with the slow ones. Each speaker gets its own delay, so it works with two, three or more devices at once, even when they all lag by different amounts.

## Features

- **A delay for every speaker** — each device in your output gets its own delay slider, tuned to the millisecond, live, by ear.
- **Runs in the background** — close the window and sync keeps playing. A menu bar icon has Start/Stop, per-speaker delay nudges, mute, and Quit.
- **Master volume and mute** — smooth, click-free gain on everything Sync Delay plays.
- **Per-speaker volume** — set the hardware volume of each device inside your aggregate output, right from the app.
- **6-band equalizer with presets** — Flat, Bass Boost, Vocal, Rock, Electronic, Acoustic, Podcast, Late Night, or your own curve.
- **Auto EQ** — listens to the song as it plays and gradually adjusts the bands so each track lands on the sound of the preset you chose.
- **Built-in updates** — new releases install from inside the app.
- **Reconnects on its own** after sleep or if a speaker drops out.
- **Level meters**, hot-plug device detection, start-on-launch, and all settings remembered.

## How it works

```
Apps ──▶ BlackHole 2ch ──▶ Sync Delay ──▶ Aggregate Device
         (system output)   (EQ + delay)    ├─ MacBook speakers   delay 220 ms
                                           ├─ Bluetooth speaker  delay 0 ms
                                           └─ TV over HDMI       delay 90 ms
```

Sync Delay captures system audio from [BlackHole](https://github.com/ExistentialAudio/BlackHole), runs it through the EQ, and writes it to every channel of an aggregate device. Each speaker's channels read from their own point further back in a lock-free ring buffer, so every speaker can lag by a different amount.

## Setup

1. **Install BlackHole 2ch**: `brew install blackhole-2ch` (or download from [existential.audio](https://existential.audio/blackhole/)).
2. **Create an Aggregate Device** in **Audio MIDI Setup** (`/Applications/Utilities`): click **+ → Create Aggregate Device** and tick your speakers — for example *MacBook Speakers* and your Bluetooth speaker. Set the built-in speakers as the clock source and enable **Drift Correction** on the others.
3. **Set your Mac's sound output to BlackHole 2ch** (System Settings → Sound → Output).
4. **Open Sync Delay**, choose *BlackHole 2ch* as the input and your aggregate as the output, and press **Start** (⌘↩). Allow microphone access when asked — macOS requires it to read from BlackHole.
5. **Tune**: under **Speakers**, leave the slowest speaker (usually Bluetooth) at 0 and raise the delay on each of the others until clicks and drum hits land together. Use the **−10 / −5 / −1** and **+1 / +5 / +10** buttons, drag the slider, or click the number to type an exact value. On the keyboard, click a speaker to highlight it; ⌘← / ⌘→ nudge it by 1 ms, ⌥⌘← / ⌥⌘→ by 5 ms and ⇧⌘← / ⇧⌘→ by 10 ms.

Closing the window keeps sync running in the menu bar. Click the menu bar icon to reopen the window or quit.

> **Volume tip:** once the system output is BlackHole, the menu-bar volume no longer reaches your speakers. Use the **Volume** slider for each speaker in Sync Delay to set its volume.

## Install

Download `Sync-Delay.zip` from the [latest release](../../releases/latest), unzip it, and drag **Sync Delay.app** to Applications.

The app is ad-hoc signed, not notarized, so the first time macOS will block it. Right-click the app → **Open** → **Open**, or run:

```bash
xattr -dr com.apple.quarantine "/Applications/Sync Delay.app"
```

Requires macOS 13 Ventura or later.

## Build from source

Needs the Xcode command-line tools (`xcode-select --install`).

```bash
./build-app.sh
```

This compiles `sync-delay.swift` into `Sync Delay.app`. The whole app is a single Swift file using SwiftUI, Core Audio and AudioToolbox; there are no dependencies.

## Updates

Sync Delay checks this repo's latest release each time it launches, and once a day while it keeps running. When a newer version exists, an **Install & Relaunch** button appears in the window; it downloads the release, replaces the app in place and reopens it. You can also check any time from **Sync Delay → Check for Updates…** or the menu bar icon.

### Publishing a new version (maintainers)

```bash
./release.sh 1.6 "Short description of what changed"
```

The script bumps the version in `SyncDelay-Info.plist`, builds and zips the app, commits, tags `v1.6`, pushes, creates the GitHub release with `Sync-Delay.zip` attached, and updates your local `/Applications` copy. Every installed copy picks it up on its next launch. Omit the notes to have GitHub generate them from commits.

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| Silence | Make sure the Mac's sound output is BlackHole 2ch and something is playing; check the Level meter. |
| "Microphone access is required" | System Settings → Privacy & Security → Microphone → enable Sync Delay. |
| A speaker is missing under Speakers | It's disconnected or not part of the aggregate. Reconnect it, check Audio MIDI Setup, then click **Refresh Devices**. |
| Still out of sync | The *early* speaker is the one to delay. If adding delay makes it worse, set that speaker back to 0 and delay the other one instead. |
| Crackles | Enable Drift Correction for non-clock devices in Audio MIDI Setup. |

For diagnostics, launch with `SYNCDELAY_DEBUG=1` to log buffer underruns/overruns.

## Thanks

- **[Tommy Jung](https://github.com/younghj)** made Sync Delay run in the background with a menu bar icon, fixed the UI freezes, added automatic reconnecting after sleep and dropouts, and made reopening the app bring back its window instead of starting a second copy.

## License

[MIT](LICENSE)

---

<p align="center">
  <img src="https://github.com/leviholliday.png?size=200" width="100" alt="Levi Holliday">
</p>

<h3 align="center">Levi Holliday</h3>
<p align="center"><em>Student · Ohio</em></p>

<p align="center">
  <a href="https://github.com/leviholliday"><img src="https://img.shields.io/badge/GitHub-181717?style=for-the-badge&logo=github&logoColor=white" alt="GitHub"></a>
  <a href="https://linkedin.com/in/leviholliday"><img src="https://img.shields.io/badge/LinkedIn-0A66C2?style=for-the-badge&logo=linkedin&logoColor=white" alt="LinkedIn"></a>
  <a href="https://x.com/leviAholliday"><img src="https://img.shields.io/badge/X-000000?style=for-the-badge&logo=x&logoColor=white" alt="X"></a>
  <a href="https://gravatar.com/leviholliday7"><img src="https://img.shields.io/badge/Gravatar-1E40AF?style=for-the-badge&logo=gravatar&logoColor=white" alt="Gravatar"></a>
  <br>
  <a href="https://open.spotify.com/user/31lc4dgi2o42hxqe5x2s3rx46boi"><img src="https://img.shields.io/badge/Spotify-1DB954?style=for-the-badge&logo=spotify&logoColor=white" alt="Spotify"></a>
  <a href="https://youtube.com/channel/UC3ZkVy3jMPHZpJiCwav-K9w"><img src="https://img.shields.io/badge/YouTube-FF0000?style=for-the-badge&logo=youtube&logoColor=white" alt="YouTube"></a>
  <a href="https://pinterest.com/leviholliday7"><img src="https://img.shields.io/badge/Pinterest-BD081C?style=for-the-badge&logo=pinterest&logoColor=white" alt="Pinterest"></a>
</p>

<p align="center">
  <strong>Built this because my MacBook and Bluetooth speaker refused to play in time. Figured I'm not the only one.</strong><br>
  Questions, bugs, or ideas for a feature — <a href="https://github.com/leviholliday/sync-delay/issues">open an issue</a> or reach out any time.
</p>
