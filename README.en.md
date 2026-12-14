<img src="icon/AppIcon.png" width="88" alt="秒截 ClipCircle">

# ClipCircle (秒截)

[中文](README.md) | **English**

A tiny macOS recorder that saves only the **last few seconds**. Press one key, get the past 10 seconds as an MP4.

No rewinding, no "start recording first", no file picker — playback never gets interrupted. Built for people who watch something cool on screen and want to keep that moment for editing later.

## Features

- **Retroactive recording.** A ring buffer keeps the last N seconds (default 10; 5/8/10/15/20/30 available). Trigger it and that window is written out.
- **One floating dot.** Always on top of other windows, including full-screen playback and every Space. Drag to reposition (remembered). Click to save, right-click for the menu.
- **Global hotkey** `⌥⇧R`. Registered through Carbon, so it needs no Accessibility permission and works from any app.
- **Full screen or a dragged region.** Recording the whole display by default; drag a rectangle to keep only the player area. The region is remembered.
- **Excludes itself.** The dot, the toast, and the app's own audio never end up in the file.
- **Visible state.** White ring + pulsing red dot = recording, green = writing, grey = paused, orange = missing permission (click it to jump to Settings).
- **Battery pause / launch at login / single-instance guard**, all in the right-click menu.

Output: MP4 (hardware H.264 + AAC), 1920×1080, ~30 fps, roughly 3–9 MB per 10 seconds. Drops straight into Premiere, Final Cut, DaVinci, JianYing.

## How it works

1. `SCStream` from **ScreenCaptureKit** delivers raw NV12 frames of the display.
2. Every frame goes straight into a `VTCompressionSession` (hardware H.264). Only the **encoded** frames are kept — about 10 MB for 10 seconds — in a ring buffer trimmed by timestamp.
3. On trigger it slices from the last keyframe at or before the target time, trims to the requested duration, and writes with `AVAssetWriter` in passthrough mode, muxing AAC audio alongside.
4. The encoder is configured for one keyframe per second, so the slice start never overshoots by more than a second and nothing is re-encoded.

Three non-obvious things this code has to do (each documented in `AGENTS.md`, because they look like bugs when "optimized" away):

- **Compressed audio buffers must be deep-copied.** If you hold on to the `CMSampleBuffer`s that `SCStream` hands you, audio delivery stops after about 1.2 seconds — the buffers are never returned to the pool.
- **The audio timing `duration` is per-sample-frame, not per-buffer.** The system reports the whole buffer's duration; feeding that into `CMSampleBufferCreateReady` multiplies it by the frame count (960×) and stalls the AAC encoder.
- **The two tracks must be pulled with `requestMediaDataWhenReady`.** Appending them from one loop while blocking on `isReadyForMoreMediaData` leaves the writer waiting for the other track and the last few frames never get written.

## Requirements

macOS 13 or later (audio capture relies on ScreenCaptureKit's `capturesAudio`). Works on Intel and Apple Silicon.

## Build

```bash
git clone <this-repo> && cd ClipCircle
./build.sh                 # needs Xcode Command Line Tools (swiftc)
open 秒截.app
```

To keep it around:

```bash
cp -R 秒截.app /Applications/
```

## Permission

First run: enable “秒截” under **System Settings › Privacy & Security › Screen & System Audio Recording**, then relaunch the app.

If it isn't listed, use the **+** button and pick `秒截.app`. Once you have denied it, macOS stops prompting — you have to flip the switch manually. To clear the record and get a fresh prompt:

```bash
tccutil reset ScreenCapture com.local.miaojie.clipcircle
```

**About signing.** macOS records screen-recording permission against the code-signing identity. With ad-hoc signing every rebuild changes the hash, so the system treats it as a brand-new app and the permission is void. `build.sh` therefore prefers your local `Apple Development` certificate (stable identity: Team ID + bundle ID) and falls back to ad-hoc only if none exists.

> **Using an AI agent to deploy this?** Hand it [AGENTS.md](AGENTS.md). It spells out which step a human must click (permission can't be granted by scripts or agents), how the agent should verify the install, and what not to break when editing code.

## Usage

| Action | Effect |
| --- | --- |
| `⌥⇧R` or click the dot | Save the last N seconds |
| Right-click the dot / menu-bar ⏺ | Duration, region, save folder, pause, launch at login |
| Drag the dot | Reposition (remembered) |

### Where clips go

- Default folder: **`~/Movies/高光片段/`** (inside your Movies folder). Created automatically on the first save.
- The filename is the save timestamp: `片段 2026-12-12 18.30.12.mp4`. Saving twice in the same second appends `-2`, so nothing is ever overwritten.
- **Change it**: right-click the dot → "更改保存位置…" and pick a folder (you can create one in the panel). Only affects future clips; existing files stay put.
- **Open it**: right-click → "打开保存文件夹", or click the toast that appears after saving to open that specific clip.
- Nothing is cleaned up automatically — 3–9 MB per 10 seconds, roughly 20–55 MB per minute of full-motion footage.
- Two gotchas: don't pick iCloud Drive or any synced folder (private clips would be uploaded); and if you pick Desktop, Documents, Downloads or an external volume, macOS will ask once for file access — just allow it.


End-user manual (Chinese): [使用说明.md](使用说明.md).

## Resource usage

Measured on a 1920×1080 display, M-series Mac:

| State | CPU (one core = 100%) | Memory |
| --- | --- | --- |
| Idle, static screen | ~5% | ~76 MB |
| Full-screen 30 fps motion | ~7% | ~76 MB |
| Paused from the menu | ~0% | ~40 MB |

The encoding runs on the hardware encoder, so the cost stays flat as resolution grows less than you'd expect. Most of the resident memory is the ring buffer plus the decoder-side surface pool.

## Known limitations

- After display sleep, system sleep or screen lock, macOS silently kills the capture stream. The app rebuilds it automatically (about 1–2 s after wake); if a press says "restarting capture", press again a second later.

- **HDCP content records black.** Netflix, Apple TV+, Disney+ and friends simply don't give up the pixels. Every screen recorder behaves the same way.
- It records a **display** (or a rectangular region of one), not a specific window.
- A completely static screen produces no frames (ScreenCaptureKit idles); recording resumes as soon as something changes. Paused video therefore costs nothing.
- Not notarized. Build it yourself; a downloaded binary would be blocked by Gatekeeper.

## Privacy

Everything happens on-device. The app makes no network requests and uploads no frames or audio.

## License

MIT