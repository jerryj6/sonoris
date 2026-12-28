<div align="center">
  <img src="assets/AppIcon.png" width="88" height="88" alt="Sonoris app icon">
  <h1>Sonoris</h1>
  <p><strong>Apple Music remote, studio parametric EQ, landscape DJ deck, and 24-bit lossless streamer for Mac.</strong></p>

  <p>
    <img src="https://img.shields.io/github/v/release/jerryj6/sonoris?style=flat-square&color=E83B4A&label=Release" alt="Release">
    <img src="https://img.shields.io/github/actions/workflow/status/jerryj6/sonoris/ci.yml?style=flat-square&label=CI" alt="CI">
    <img src="https://img.shields.io/badge/macOS-26%2B-111114?style=flat-square" alt="macOS 26+">
    <img src="https://img.shields.io/badge/Swift-6-F05138?style=flat-square" alt="Swift 6">
    <img src="https://img.shields.io/badge/License-MIT-0F7A51?style=flat-square" alt="License: MIT">
  </p>

  <p>
    <a href="#quick-start">Quick start</a> ·
    <a href="#architecture">Architecture</a> ·
    <a href="#smart-auto-eq">Smart Auto-EQ</a> ·
    <a href="#audio-streaming">Audio streaming</a> ·
    <a href="#api">API</a> ·
    <a href="docs/DEPLOY.md">Deploy guide</a> ·
    <a href="CHANGELOG.md">Changelog</a>
  </p>
</div>

## Screenshots

<p align="center">
  <img src="docs/screenshots/nowplaying.png" width="195" alt="Now Playing in light mode with player controls and live Up next queue">
  <img src="docs/screenshots/nowplaying-dark.png" width="195" alt="Now Playing in dark mode with Liquid Glass controls">
  <img src="docs/screenshots/lyrics.png" width="195" alt="Time-synced Apple Music lyrics with animated ambient backdrop">
</p>
<p align="center">
  <img src="docs/screenshots/library.png" width="195" alt="Library with inline search, category strip, playlists, and album grid">
  <img src="docs/screenshots/eq.png" width="195" alt="Equalizer with Smart Auto-EQ, output tuning, and 10-band curve">
  <img src="docs/screenshots/settings.png" width="195" alt="Settings with theme, accent color picker, and playback outputs">
</p>

## What it does

Sonoris runs in your macOS menu bar and serves a web remote on port `7777` over Wi-Fi, Bonjour (`.local`), or Tailscale. It opens directly on the current track and queue so you can control playback, reorder songs, switch speakers, and adjust EQ from your phone.

| Area | Features |
| --- | --- |
| **Now & queue** | Native Apple Music Remote (`DACP`) in-place drag reorder (`< 2 ms`, zero focus steal, zero popups), single-song queue preservation, swipe actions, honest `From` / `Playing next` context, and tap artwork to focus the cover. |
| **Live lyrics** | Syllable- and line-synced lyrics with WS-clock calibration, LRC `[offset:]` support, instrumental interlude dots, tap-to-seek, static fallback, and side-by-side desktop mode. |
| **Library & search** | Inline search across Apple Music catalog and your library, `Add to queue` actions, custom playlist covers, Favorites, album and artist views, and `Library` vs `All + playlists` scope. |
| **Studio Equalizer** | Native macOS 26 32-bit float `CoreAudioTap` DSP engine with unified 16-band Parametric EQ (Retina draggable biquad curve), 42 Smart Auto-EQ profiles rebuilt across 4 transducer targets (`168` verified click-free curves), and per-device output tuning for AirPods, Mac speakers, iPhone speaker, and Reference. |
| **Landscape DJ Deck** | Auto-rotating 3-zone club horizontal DJ station over live Apple Music: dual 50 Hz RGB beatgrid waveforms, dual-zone jogs, LR4 3-band Isolator/Club EQ, Cytomic ZDF filters, 3-stem `VOX`/`DRM`/`BAS` DSP, post-fader Beat FX rack, `4B`/`8B` Freeze Loop, Deck B CDJ (`CUE`, 8 Hot Cues, Auto-Loop, Slip Mode, WSOLA Key Lock, `LOAD LOCK`), 8-pad synth, 16-step sequencer, and 5-drill Interactive DJ Academy. |
| **Outputs & streaming** | Switch between Mac speakers, AirPlay, and Bluetooth, or stream bit-exact 24-bit Lossless ALAC / FLAC audio (`44.1`–`192 kHz`) with ARM64 lock-free HAL capture, instant gap recovery, and 20 Hz sub-frame glitch diagnostics. |
| **Mac host** | Silent-launch macOS 26 Liquid Glass menu bar popover (with live scrubbable progress) and setup window with guided Apple Music Remote pairing and synced theme/accent color. |

## Permissions

- **Music Automation:** Required for playback, queue updates, library fallback, and silent Manual EQ writes.
- **Accessibility:** Required only for Apple Music catalog actions (`Play`, `Play next`, `Add to library`) and EQ power toggle.
- **Screen and System Audio Recording:** Required only for streaming audio to your phone.
- **Local Network (macOS 15+):** Allow Sonoris in System Settings under Privacy & Security if your phone cannot reach port `7777`.
- **iPhone Home Screen:** Open the Mac URL in Safari and add Sonoris to your Home Screen before pairing. A two-minute PIN grace window covers setup.
- **Release builds:** CI releases use ad-hoc signing. On first launch, right-click `Sonoris.app` and choose **Open**.

## Quick start

### Release archive (Apple Silicon)

1. Download `Sonoris-macos-arm64.zip` from [GitHub Releases](https://github.com/jerryj6/sonoris/releases) and move `Sonoris.app` into `/Applications`.
2. Right-click `Sonoris.app`, choose **Open**, and approve Music Automation.
3. Open the URL from the Sonoris menu bar app in Safari on your iPhone.
4. Tap **Share**, then **Add to Home Screen**.
5. Launch **Sonoris** from your Home Screen and enter the 6-digit PIN.

### Build from source

```sh
git clone https://github.com/jerryj6/sonoris.git
cd sonoris
./build.sh
open build/Sonoris.app
```

To run with fixture songs instead of your Apple Music library:

```sh
SONORIS_DEMO=1 build/Sonoris.app/Contents/MacOS/Sonoris --demo
```

See [`docs/DEPLOY.md`](docs/DEPLOY.md) for signing, Tailscale HTTPS, and release steps.

## Architecture

```mermaid
flowchart LR
  subgraph client ["Phone / iPad / Desktop"]
    ui["Web remote (Now, Lyrics, Library, EQ, Settings)"]
    audio["24-bit Lossless ALAC / FLAC fMP4 player"]
  end
  subgraph mac ["Sonoris macOS host (:7777)"]
    srv["Server (FlyingFox HTTP + WS)"]
    core["RelayCore (state, queue conductor, Auto-EQ)"]
    mc["MusicController (ITLibrary, CoreAudio, AX)"]
    sc["AudioStreamer (ScreenCaptureKit, ALAC / FLAC)"]
  end
  music["Apple Music"]
  ui -->|"WS cmd / HTTP gzip"| srv
  srv -->|"state deltas"| ui
  sc -->|"24-bit ALAC / FLAC fMP4"| audio
  srv <--> core
  core <--> mc
  mc <--> music
  music -.-> sc
```

| Module | Role | Path |
| --- | --- | --- |
| `SonorisCore` | 42 EQ profiles, output-target curves, and genre matching engine | [`Sources/SonorisCore/EQProfiles.swift`](Sources/SonorisCore/EQProfiles.swift) |
| `SonorisApp` | Menu bar app, setup window, and device controls | [`Sources/Sonoris/SonorisApp.swift`](Sources/Sonoris/SonorisApp.swift) |
| `RelayCore` | Playback state, native queue mirror & zero-popup conductor, discovery, artwork cache, and demo fixtures | [`Sources/Sonoris/RelayCore.swift`](Sources/Sonoris/RelayCore.swift) |
| `MusicController` | `ITLibrary` indexing, CoreAudio volume/outputs, background AX actions, and EQ writes | [`Sources/Sonoris/MusicController.swift`](Sources/Sonoris/MusicController.swift) |
| `AudioDSPEngine` | Lock-free 32-bit float 16-band Parametric EQ, 30s Deck A buffer, Deck B loop/file player, FX rack, 8-voice beat synth, and 16-step sequencer | [`Sources/Sonoris/AudioDSPEngine.swift`](Sources/Sonoris/AudioDSPEngine.swift) |
| `CoreAudioTap` | Native macOS 26 `AudioHardwareCreateProcessTap` per-process `Music.app` DSP & routing tap | [`Sources/Sonoris/CoreAudioTap.swift`](Sources/Sonoris/CoreAudioTap.swift) |
| `DACPClient` | Native Apple Music Remote (`_touch-able._tcp`) client & 4-digit PIN pairing for background queue control | [`Sources/Sonoris/DACPClient.swift`](Sources/Sonoris/DACPClient.swift) |
| `AudioStreamer` | `CoreAudioTap` + `ScreenCaptureKit` capture to 24-bit ALAC/FLAC fMP4, AudioWorklet PCM, and 24-bit WAV | [`Sources/Sonoris/AudioStreamer.swift`](Sources/Sonoris/AudioStreamer.swift) |
| `LosslessFMP4Streamer` | Native `AudioToolbox` 24-bit ALAC and FLAC ISO BMFF fMP4 encoder | [`Sources/Sonoris/LosslessFMP4Streamer.swift`](Sources/Sonoris/LosslessFMP4Streamer.swift) |
| `LyricsService` | Parallel syllable/line lyrics fetch, duration/offset matching, prefetch queue, and AX fallback | [`Sources/Sonoris/LyricsService.swift`](Sources/Sonoris/LyricsService.swift) |
| `Server` | HTTP and WebSocket server with shared command dispatch and gzip caching | [`Sources/Sonoris/Server.swift`](Sources/Sonoris/Server.swift) |
| `Web` | Remote UI (`index.html`, `app.css`, `app.js`, `sw.js`) | [`Web/`](Web/) |
| `tools` | Icon generator, EQ DSP verifier, and web asset inliner | [`tools/`](tools/) |

## Smart Auto-EQ

`SmartEQEngine` picks one of 42 ten-band EQ profiles (`32 Hz` to `16 kHz`) when the track changes. It scores local genre tags, title and album cues, cached iTunes genre lookups, and artist defaults, then composites the curve for each device's output target (`AirPods`, `Speaker`, `iPhone`, or `Reference`) with safe zero-clipping preamp headroom. Changes write to `Music.app`'s `Manual` EQ preset silently.

## Audio streaming

Choose **This phone** under Playback output to route Mac audio to your phone. The server captures audio with `ScreenCaptureKit` at your Mac's native sample rate (`44.1`–`192 kHz`), locks your Mac speakers muted while streaming, and encodes bit-exact **24-bit ALAC** (`/ws-audio-alac`) and **24-bit FLAC** (`/ws-audio-flac`) inside fragmented MP4 (`fMP4`) via Apple `AudioToolbox`. iOS Safari plays ALAC/FLAC off the main thread through `ManagedMediaSource` for native buffering and Lock Screen continuity, with automatic lossless failover to an `AudioWorklet` PCM jitter buffer (`/ws-audio-pcm`) and 24-bit WAV (`/stream`).

## API

All routes except `POST /api/pair` require `?key=<token>` or `X-Sonoris-Key` and reject removed `X-Device-Id` clients.

| Endpoint | Purpose |
| --- | --- |
| `POST /api/pair` | Exchange a 6-digit PIN for the access key |
| `GET /api/ping` | Health check and discovered host URLs |
| `GET /api/state` | Player state, active track, queue, transitions, and EQ |
| `GET /api/library` | Gzipped library payload with `ETag` (`?r=1` refreshes) |
| `POST /api/control` | Playback actions (`play`, `pause`, `playpause`, `next`, `previous`, `seek`, `volume`, `mute`, `shuffle`, `repeat`, `favorite`) |
| `POST /api/play` | Start a queue or add/remove an item (`next`, `later`, `remove`) |
| `POST /api/queue/reorder` | Move an Up next item (`from`, `to`) |
| `POST /api/queue/clear` | Clear upcoming songs after the current track |
| `GET, POST /api/automix` | Read or set transition mode (`off`, `crossfade`, `automix`) and duration |
| `GET, POST /api/eq` | Read or update EQ power, Auto-EQ, preamp, bands, profile, flatten, or rematch |
| `GET /api/search?q=` | Apple Music catalog search via iTunes Search API |
| `POST /api/catalog` | Run a catalog action (`play`, `next`, `later`, `add`) |
| `GET, POST /api/airplay` | List or switch Mac, AirPlay, and Bluetooth outputs |
| `GET, POST /api/stream` | Stream counters and Screen Recording permission check |
| `GET /api/lyrics` | Time-synced syllable/line lyrics (or static fallback) for the current track |
| `GET /api/perf` | AppleScript timing and audio stream telemetry |
| `GET /api/devices` | List paired devices (`rename` and `remove` via POST) |
| `GET /art?pl=&id=&w=` | Cached JPEG artwork (`max-age=31536000, immutable`) |
| `WS /ws` | Live state deltas, commands, clock ping/pong, theme sync, and `hello.libVer` |
| `WS /ws-audio-alac` | Binary 24-bit bit-exact Apple Lossless (ALAC) fMP4 stream (`44.1`–`192 kHz`) |
| `WS /ws-audio-flac` | Binary 24-bit bit-exact Lossless FLAC fMP4 stream (also aliased at `/ws-audio-lossless`) |
| `WS /ws-audio-pcm` | Uncompressed lossless PCM stream for `AudioWorklet` jitter-buffer fallback |
| `GET /stream` | Live 24-bit uncompressed WAV fallback stream |

## License

MIT License ([`LICENSE`](LICENSE)).
