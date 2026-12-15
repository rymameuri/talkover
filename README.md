<p align="center">
  <img src="Icon/icon.png" width="160" alt="Talkover icon">
</p>

<h1 align="center">Talkover</h1>

<p align="center">
  A small, free macOS screen recorder that captures your <b>screen</b>, your <b>computer's audio</b> and your <b>microphone</b>,<br>
  and mixes them so your voice never gets buried.
</p>

<p align="center">
  <img src="docs/screenshot.png" width="440" alt="Talkover window: screen and microphone pickers, audio priority set to My voice, auto-ducking on, and a red Start Recording button">
</p>

---

macOS's built-in recorder can't capture the sound your Mac is playing. Most tools that can need a virtual audio driver, and they give you one flat mix where a loud video drowns out what you're saying.

Talkover records everything natively with Apple's ScreenCaptureKit, with no drivers or extensions. You choose whose audio wins: your voice, the computer, or an even balance. It can also **turn the computer audio down automatically while you talk**, the way a radio presenter's "talkover" button lowers the music.

## Features

- 🖥️ **Screen recording** of any connected display at full Retina resolution and up to 60 fps
- 🔊 **Computer audio**: whatever your Mac is playing (videos, calls, games, music)
- 🎙️ **Microphone**, with a picker for any built-in, USB or Bluetooth mic
- ⚖️ **Audio priority**: *My voice*, *Equal* or *Computer audio*
- 🦆 **Auto-ducking**: computer audio fades down while you speak and back up when you stop
- 🎬 **One shareable MP4**: H.264 video and a single mixed AAC track that plays correctly in YouTube, Slack, QuickTime, browsers and more
- 🙈 Hides its own window from the recording
- ⌨️ **⌘⇧R** to start/stop, plus a menu bar icon
- 🔒 100% local: no accounts, no network, no tracking

## Requirements

- **macOS 15 Sequoia or later**: microphone capture through ScreenCaptureKit needs macOS 15
- Apple Silicon or Intel
- To build from source: **Xcode 16+** or just the **Command Line Tools** (`xcode-select --install`)

## Download

1. Download **Talkover-1.0.0.zip** from the [latest release](https://github.com/rymameuri/talkover/releases/latest) and unzip it.
2. Drag **Talkover.app** into your **Applications** folder.
3. Open it. The first time, macOS will say it *"could not verify Talkover is free of malware"*. That's because the app isn't notarized by Apple (notarizing requires a paid Apple Developer account), not because anything is wrong with it. To allow it once:
   - Click **Done** on that message.
   - Open **System Settings › Privacy & Security**, scroll down to *"Talkover was blocked…"*, click **Open Anyway** and confirm.

   Or, in Terminal:

   ```bash
   xattr -dr com.apple.quarantine /Applications/Talkover.app
   ```

The download runs on both Apple Silicon and Intel Macs with macOS 15 Sequoia or later.

## Build from source

If you'd rather build it yourself:

```bash
git clone https://github.com/rymameuri/talkover.git
cd talkover
./build.sh
open Talkover.app
```

## First launch

macOS asks for two permissions:

1. **Screen & System Audio Recording**: turn on Talkover in *System Settings › Privacy & Security*, then quit and reopen the app. macOS requires the restart.
2. **Microphone**: asked the first time you record with the mic on.

> **Note on rebuilds:** `build.sh` signs the app with your *Apple Development* certificate if you have one, so macOS remembers the permissions across rebuilds. Without one it signs ad hoc, and macOS may ask again after each rebuild.

## Using it

1. Choose the screen and which audio sources to record.
2. Pick an **audio priority**:

   | Priority | Your mic | Computer audio |
   |---|---|---|
   | **My voice** (default) | 100% | 50% |
   | **Equal** | 85% | 85% |
   | **Computer audio** | 45% | 100% |

3. Optionally keep **Turn computer audio down while I talk** on. While you speak, computer audio drops to 30% of its level.
4. Press **Start Recording** (or ⌘⇧R). Press it again to stop.

Recordings are saved to `~/Movies/Screen Recordings/`.

The priority and ducking settings are applied when the recording is saved, so you can change them in the middle of a recording.

## How it works

```
ScreenCaptureKit ──► screen frames ──┐
                 ──► computer audio ─┼─► CaptureWriter ──► raw .mov (3 separate tracks)
                 ──► microphone ─────┘                          │
                                                                ▼
                         Exporter: find speech in the mic track, apply priority volumes
                         and ducking ramps, mix to one stereo track, copy video as-is
                                                                │
                                                                ▼
                                                    ~/Movies/Screen Recordings/*.mp4
```

- **Capture** ([`Sources/Recorder.swift`](Sources/Recorder.swift)): an `SCStream` delivers screen frames, system audio and mic audio, all stamped against the same clock so they stay in sync.
- **Raw file** ([`Sources/Engine.swift`](Sources/Engine.swift), `CaptureWriter`): writes video with the hardware H.264 encoder (HEVC above 4K) and keeps computer audio and mic as separate, labelled tracks, so the balance can be decided later.
- **Mixdown** (`Exporter`): measures the mic's loudness in 50 ms windows against its own background noise to find when you're talking. It then builds an `AVAudioMix` with the priority volumes and smooth fade-down/fade-up ramps around your speech, and mixes everything into one AAC track. The video is copied without re-encoding, so saving takes seconds.
- **UI** ([`Sources/App.swift`](Sources/App.swift)): SwiftUI window and menu bar extra.

## Tests

The capture and mix engine has an end-to-end test that needs no screen or mic permission. It generates synthetic screen frames, a "computer audio" tone and a "mic" tone that only speaks for part of the time. It records them in real time with the real engine, then checks levels, ducking, the stereo-mic handling and the output format for every priority:

```bash
./Tests/run.sh
```

## Troubleshooting

- **The permission is on, but the app still says it needs Screen Recording.** Quit and reopen Talkover. If you rebuilt without a development certificate, remove Talkover from the list in System Settings and add it again.
- **No computer audio from a particular app.** Some apps (for example, DRM-protected video players) block capture.
- **Audio from AirPods or other Bluetooth headphones sounds bad while recording.** Using a Bluetooth headset's *mic* switches it into low-quality "call" mode. Use the Mac's built-in mic or a USB mic instead, and keep the headphones for listening.
- **Something went wrong while saving.** Talkover keeps the raw `.mov` next to where the `.mp4` would have been, so the recording isn't lost.

## Project layout

```
Sources/
  App.swift        SwiftUI window, record button, menu bar
  Recorder.swift   ScreenCaptureKit setup, start/stop, permissions
  Engine.swift     CaptureWriter (raw file) + Exporter (priority, ducking, mixdown)
Tests/
  run.sh           builds and runs the engine test
  MixTest/main.swift
Icon/
  make_icon.swift  draws the app icon → icon.png
docs/
  screenshot.png   README screenshot (made with --snapshot)
build.sh           builds Talkover.app (--release: universal zip in dist/)
```

## Contributing

Issues and pull requests are welcome. Ideas that would fit well:

- Record a single window or app instead of a whole display
- Adjustable ducking strength and mic/computer volume sliders
- Countdown before recording and a global hotkey
- Webcam overlay

Please run `./Tests/run.sh` before opening a PR that touches `Engine.swift`.

If you change the UI, refresh the README screenshot (Talkover needs Screen Recording permission for this):

```bash
./build.sh && open -W Talkover.app --args --snapshot "$PWD/docs/screenshot.png"
```

## License

[MIT](LICENSE)
