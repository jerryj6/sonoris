<div align="center">
  <img src="assets/AppIcon.png" width="88" height="88" alt="Sonoris app icon">
  <h1>Sonoris</h1>
  <p><strong>Hands-off Apple Music remote, unified queue, Smart Auto-EQ, and 384 kbps live audio streaming for macOS — served as a Liquid Glass iOS PWA.</strong></p>

  <p>
    <img src="https://img.shields.io/github/v/release/jerryj6/sonoris?style=flat-square&color=FC3C44&label=Release" alt="Release">
    <img src="https://img.shields.io/github/actions/workflow/status/jerryj6/sonoris/ci.yml?style=flat-square&label=CI" alt="CI">
    <img src="https://img.shields.io/badge/macOS-15%2B-1D1D1F?style=flat-square" alt="macOS 15+">
    <img src="https://img.shields.io/badge/Swift-6-F05138?style=flat-square" alt="Swift 6">
    <img src="https://img.shields.io/badge/License-MIT-0F7A51?style=flat-square" alt="License: MIT">
  </p>

  <p>
    <a href="#quick-start">Quick Start</a> ·
    <a href="#architecture">Architecture</a> ·
    <a href="#smart-auto-eq">Smart Auto-EQ</a> ·
    <a href="#audio-streaming">Audio Streaming</a> ·
    <a href="#api">API</a> ·
    <a href="docs/DEPLOY.md">Deploy Guide</a> ·
    <a href="CHANGELOG.md">Changelog</a>
  </p>
</div>

## Screenshots

<p align="center">
  <img src="docs/screenshots/library.png" width="195" alt="Sonoris Library home with Liquid Glass mini player and pill tab bar">
  <img src="docs/screenshots/nowplaying.png" width="195" alt="Sonoris Now Playing sheet with WebGL sliders and Shuffle/Repeat controls">
  <img src="docs/screenshots/eq.png" width="195" alt="Sonoris Equalizer with Smart Auto-EQ, live curve, and 10-band mixer">
  <img src="docs/screenshots/settings.png" width="195" alt="Sonoris Settings with hex/spectrum accent picker and Playback Output">
</p>

<p align="center">
  <sub>Actual browser captures at a 390 × 844 CSS-pixel mobile viewport running in <code>--demo</code> fixture mode, not device mockups. <a href="docs/screenshots/pairing.png">Pairing gate screenshot</a>.</sub>
</p>

## What it does

Sonoris sits in your macOS menu bar and hosts a gzipped HTTP + bidirectional WebSocket server on `:7777` so your iPhone, iPad, or desktop browser over **Wi-Fi**, **Bonjour (`.local`)**, or **Tailscale** can control `Music.app` across the room in under 100 ms.

| Surface | Capabilities |
| --- | --- |
| **Mac Host** | Guided Setup window (Automation, Accessibility & Screen Recording checks, zero-subprocess network picker, QR + 6-digit PIN, Copy Access Key, Launch at login), Connected Devices panel, Now Playing overview |
| **Library & Search** | Fast `ITLibrary` indexing with deduplicated `tracks[tid]` payload, `Library` vs `All + Playlists` scope, custom playlist covers + 2×2 mosaics, Favorites strip, chunked `Songs` list, unified search across playlists, artists, albums, songs & Apple Music catalog |
| **Queue & Transitions** | Unified queue with Play Next / Play Last, drag-to-reorder, Clear Queue, Shuffle/Repeat, and genre-aware AutoMix or 2–12 s Crossfade transitions |
| **Liquid Glass PWA** | Floating morphing pill tab bar with draggable refractive lens, progressive-blur headers, mini-player progress hairline, desktop 2-column Now Playing with demand-driven WebGL sliders, full hex + spectrum accent color picker (`--accent-ink`), keyboard shortcuts, and 1-click device removal |

## Permissions & Scope Notes

> [!IMPORTANT]
> - **Music Automation** — required for playback, queue handoff, library fallback, and silent Manual EQ writes.
> - **Accessibility** — required only for unowned Apple Music catalog actions (`Play`, `Play Next`, `Add to Library`) and EQ power toggle.
> - **Screen & System Audio Recording** — required only for live audio restreaming (`/ws-audio` and `/stream`).
> - **Local Network (macOS 15+)** — allow Sonoris under **System Settings → Privacy & Security → Local Network** if your phone cannot reach `:7777` on Wi-Fi.
> - **iPhone Home Screen PWA** — tap **Share → Add to Home Screen** in Safari *before* pairing so standalone storage only prompts once (a 2-minute PIN grace window also covers back-to-back Safari + PWA pairing).
> - **Ad-hoc signed releases** — CI builds are not notarized. On first launch, right-click `Sonoris.app` → **Open** (or `xattr -dr com.apple.quarantine /Applications/Sonoris.app`).

## Quick Start

### Option A — Release archive (Apple Silicon)

1. Download `Sonoris-macos-arm64.zip` from [GitHub Releases](https://github.com/jerryj6/sonoris/releases) and move `Sonoris.app` into `/Applications`.
2. Right-click → **Open** on first launch, then approve **Music Automation** (and optionally Accessibility / Screen Recording).
3. On iPhone Safari, open the URL shown in the Sonoris menu bar app, tap **Share → Add to Home Screen**, launch **Sonoris**, and enter the 6-digit PIN once.

### Option B — Build from source

```sh
git clone https://github.com/jerryj6/sonoris.git
cd sonoris
./build.sh
open build/Sonoris.app
```

To explore with fixture library data and procedural artwork (never touches `Music.app` or your personal library):

```sh
SONORIS_DEMO=1 build/Sonoris.app/Contents/MacOS/Sonoris --demo
```

See [`docs/DEPLOY.md`](docs/DEPLOY.md) for signing, Tailscale HTTPS Serve, and release packaging.

## Architecture

```mermaid
flowchart LR
  subgraph client ["iPhone / iPad / Desktop PWA"]
    ui["Liquid Glass UI (WebGL + SVG)"]
    audio["Web Audio IMA-ADPCM + MediaSession"]
  end
  subgraph mac ["Sonoris macOS Host (:7777)"]
    srv["Server (FlyingFox gzip / ETag / WS)"]
    core["RelayCore (Delta State + Auto-EQ)"]
    mc["MusicController (ITLibrary + CoreAudio + AX)"]
    sc["AudioStreamer (ScreenCaptureKit)"]
  end
  music["Apple Music.app"]
  ui -->|"WS cmd / HTTP gzip"| srv
  srv -->|"hello.libVer / qVer delta"| ui
  sc -->|"972 B / 20 ms ADPCM"| audio
  srv <--> core
  core <--> mc
  mc <--> music
  music -.-> sc
```

| Module | Purpose | Location |
| --- | --- | --- |
| `SonorisCore` | 22 headroom-safe EQ profiles and Smart Auto-EQ engine | [`Sources/SonorisCore/EQProfiles.swift`](Sources/SonorisCore/EQProfiles.swift) |
| `SonorisApp` | SwiftUI `MenuBarExtra`, Setup, Devices, and Now Playing host | [`Sources/Sonoris/SonorisApp.swift`](Sources/Sonoris/SonorisApp.swift) |
| `RelayCore` | Optimistic-first state machine, Bonjour/Tailscale discovery, FNV-1a artwork disk cache, `--demo` fixtures | [`Sources/Sonoris/RelayCore.swift`](Sources/Sonoris/RelayCore.swift) |
| `MusicController` | `ITLibrary` deduplicated indexing, CoreAudio volume/output, AX catalog automation, silent Manual EQ | [`Sources/Sonoris/MusicController.swift`](Sources/Sonoris/MusicController.swift) |
| `AudioStreamer` | `ScreenCaptureKit` capture with headless window fallback -> **IMA-ADPCM (`384 kbps`)** & `24-bit` WAV | [`Sources/Sonoris/AudioStreamer.swift`](Sources/Sonoris/AudioStreamer.swift) |
| `Server` | FlyingFox HTTP/WS server with pre-gzipped static assets, `ETag`/`304`, nonisolated auth gate | [`Sources/Sonoris/Server.swift`](Sources/Sonoris/Server.swift) |
| `Web` | Compact single-page Liquid Glass PWA (`index.html`, `app.css`, `app.js`, `sw.js`) | [`Web/`](Web/) |
| `tools` | Programmatic CoreGraphics icon / `.icon` / `.icns` / `.ico` generator and asset inliner | [`tools/`](tools/) |

### Measured Performance & Footprint

- **Codebase:** `4,973` total LOC across Swift, Web, and tools (cut **51.6%** from the `10,273` LOC baseline with zero feature or visual downgrade).
- **Cold-load payload:** `GET /` (inlined HTML+CSS+JS) compresses from `153.8 KB` to **`41.4 KB` gzip** (`-73.1%`), with `304 Not Modified` on warm reloads.
- **Library caching:** Deduplicated `tracks[tid]` JSON with `ETag`/`304` and WebSocket `hello.libVer` skip avoids re-downloading the library on reconnect.
- **Real-time control:** Bidirectional `/ws` `cmd` frames deliver optimistic state deltas (`hasQ=false` when queue is unchanged) with sub-15 ms localhost command RTT.
- **Audio streaming:** `/ws-audio` sends 4:1 stereo IMA-ADPCM (`972 B` / 20 ms = **`384 kbps`**, `-74.7%` bandwidth vs uncompressed 16-bit PCM).

## Smart Auto-EQ

Sonoris replaces `Music.app`'s built-in presets with **22 headroom-compensated 10-band curves** (`32 Hz` – `16 kHz`) across Rock, Metal, Indie, Pop, Hip-Hop/808, R&B, House, Drum & Bass, Ambient/Lo-Fi, Jazz, Classical, Folk, Country, Funk/Disco, Reggae/Dub, Latin/Afrobeats, Spoken Word, and Late Night listening. On each track change, `SmartEQEngine` scores local genre tags, title/album cues, cached iTunes Search `primaryGenreName` enrichment, and artist priors — writing silently to `Music.app`'s `Manual` EQ preset without flashing the Equalizer window.

## Audio Streaming

Select **This Device (Low-Latency Stream)** under **Playback Output** (or the Now Playing AirPlay button) to route `Music.app` audio to your phone via `ScreenCaptureKit` while muting the Mac speakers automatically. `/ws-audio` streams **48 kHz stereo IMA-ADPCM (`384 kbps`)** into a `MediaStreamAudioDestinationNode` attached to an `<audio>` element so playback continues on iOS Lock Screen and in the background with live `MediaSession` controls. Lossless **48 kHz / 24-bit WAV** remains available at `/stream`.

## API

All `/api/*` endpoints (except `POST /api/pair`), `/ws`, `/ws-audio`, `/stream`, and `/art` require `?key=<token>` or `X-Sonoris-Key` and reject removed `X-Device-Id` clients.

| Endpoint | Description |
| --- | --- |
| `POST /api/pair` | Exchange 6-digit `{ code, deviceId, pwa }` PIN for the access key (2-min grace window) |
| `GET /api/ping` | Health check and discovered `wifi`, `bonjour`, `tailscale`, `localhost` URLs |
| `GET /api/state` | Player snapshot, current track, queue (`qVer`), transitions, and Smart Auto-EQ state |
| `GET /api/library` | Gzipped deduplicated `{ tracks, library, playlists, ver }` with `ETag`/`304` (`?r=1` refreshes) |
| `POST /api/control` | `{ action, value, key }` — `play pause playpause next previous seek volume mute shuffle repeat favorite` |
| `POST /api/play` | Start queue `{ key, ids, label, ctx }` or edit `{ key, mode: "next" \| "later" \| "remove" }` |
| `POST /api/queue/reorder` | Reorder Up Next queue item `{ from, to }` |
| `POST /api/queue/clear` | Clear upcoming tracks while preserving the current track |
| `GET, POST /api/automix` | Read or set `{ mode: "off" \| "crossfade" \| "automix", seconds }` |
| `GET, POST /api/eq` | Read or update EQ power, Smart Auto-EQ, preamp, band `1–10`, profile ID, or `flatten`/`rematch` |
| `GET /api/search?q=` | Cached Apple Music catalog song search via iTunes Search API |
| `POST /api/catalog` | Execute catalog action `{ mode: "play" \| "next" \| "later" \| "add", track }` |
| `GET, POST /api/airplay` | Cached Mac / AirPlay / Bluetooth output list and optimistic speaker switching |
| `GET, POST /api/stream` | Streaming stats & Screen Recording permission probe/request |
| `GET /api/perf` | AppleScript timing metrics and audio stream packet/drop counters |
| `GET /api/devices` | List paired devices; `POST /api/devices/rename` and `POST /api/devices/remove` manage access |
| `GET /art?pl=&id=&w=` | FNV-1a disk-cached JPEG artwork (`public, max-age=31536000, immutable`) |
| `WS /ws` | Bidirectional `hello` (`libVer`), `ping`/`pong`, `cmd`, delta `state`, `eq`, and `library` pushes |
| `WS /ws-audio` | Binary **48 kHz stereo IMA-ADPCM (`384 kbps`)** 20 ms packets (`972 B`) |
| `GET /stream` | Live **48 kHz / 24-bit** uncompressed LPCM WAV stream |

## License

Licensed under the **MIT License** ([`LICENSE`](LICENSE)).
