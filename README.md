<div align="center">
  <img src="assets/AppIcon.png" width="88" height="88" alt="Sonoris app icon">
  <h1>Sonoris</h1>
  <p><strong>Hands-off Apple Music remote, unified queue, and Smart Auto-EQ for macOS — served as a Liquid Glass iOS PWA.</strong></p>

  <p>
    <img src="https://img.shields.io/github/v/release/jerryj6/sonoris?style=flat-square&color=FC3C44&label=Release" alt="Release">
    <img src="https://img.shields.io/github/actions/workflow/status/jerryj6/sonoris/ci.yml?style=flat-square&label=CI" alt="CI">
    <img src="https://img.shields.io/badge/macOS-15%2B-1D1D1F?style=flat-square" alt="macOS 15+">
    <img src="https://img.shields.io/badge/License-MIT-0F7A51?style=flat-square" alt="License: MIT">
  </p>

  <p>
    <a href="#quick-start">Quick Start</a> ·
    <a href="#smart-auto-eq">Smart Auto-EQ</a> ·
    <a href="#liquid-glass-tuner">Liquid Glass Tuner</a> ·
    <a href="docs/DEPLOY.md">Deploy Guide</a> ·
    <a href="CHANGELOG.md">Changelog</a>
  </p>
</div>

## Screenshots

<p>
  <img src="docs/screenshots/library.png" width="240" alt="Sonoris Library home with floating Liquid Glass mini player and pill tab bar">
  <img src="docs/screenshots/nowplaying.png" width="240" alt="Sonoris Now Playing sheet with WebGL refractive sliders and blurred backdrop">
  <img src="docs/screenshots/eq.png" width="240" alt="Sonoris Equalizer with Smart Auto-EQ, 10-band mixer, and 22 curated profiles">
</p>

Actual browser captures at a 390 × 844 CSS-pixel mobile viewport running in `--demo` fixture mode, not device mockups. [Pairing gate screenshot](docs/screenshots/pairing.png).

## What it does

Sonoris lives in your macOS menu bar and hosts a local HTTP/WebSocket server on `:7777` so your iPhone, iPad, or browser over **Wi-Fi**, **Bonjour (`.local`)**, or **Tailscale** can control `Music.app` across the room while audio stays on your Mac.

| Surface | Capabilities |
| --- | --- |
| **Mac Host** | Guided 3-step Setup window (Automation + Accessibility checks, network picker, QR + 6-digit PIN), Connected Devices panel, Now Playing overview |
| **Library & Search** | Fast `ITLibrary` indexing with AppleScript fallback, `Library` vs `All + Playlists` scope toggle, compilation grouping, 2×2 playlist mosaics, recent searches, unified search across playlists and Apple Music catalog |
| **Catalog Queuing** | Plays, inserts (`Play Next` / `Play Last`), reorders, and adds unowned Apple Music catalog tracks to library via `Music.app` Accessibility automation |
| **Liquid Glass PWA** | Floating morphing pill tab bar (tap active tab to pop to root), live SVG EQ frequency graph (`Flatten` / `Match Track`), Now Playing artwork scaling & swipe-to-skip, WebGL chromatic sliders, desktop keyboard shortcuts, 6 accent themes, and live Liquid Glass Tuner |

## Smart Auto-EQ

Sonoris replaces macOS Music's built-in presets with **22 headroom-compensated 10-band curves** (`32 Hz` – `16 kHz`) spanning Rock, Metal, Indie, Pop, Hip-Hop/808, R&B, House, Drum & Bass, Ambient/Lo-Fi, Jazz, Classical, Folk, Country, Funk/Disco, Reggae/Dub, Latin/Afrobeats, Spoken Word, and Late Night listening in [`EQProfiles.swift`](Sources/SonorisCore/EQProfiles.swift).

When **Smart Auto-EQ** is enabled, each track change scores:

1. **Genre metadata** from the library/track tag (weighted primary signal)
2. **Title & album cues** (e.g. `Acoustic`, `Unplugged`, `Symphony`, `Lo-Fi`, `Club Mix`, `Podcast`)
3. **iTunes Search enrichment** (cached async lookup for `primaryGenreName` when local genre is blank or `"Music"`)
4. **Artist priors** as a tie-breaker

Matched curves write silently to `Music.app`'s `Manual` EQ preset via AppleScript without opening or flashing the Equalizer window. Manual profile or slider changes lock an override for the current track.

## Liquid Glass Tuner

Under **Settings → Liquid Glass**, you can switch presets (**Clear**, **Regular**, **Frosted**) or tune **Blur Radius**, **Bezel Refraction**, **Chromatic Dispersion**, **Specular Rim**, and **Frost Opacity** in real time against an interactive glass preview lens. Chromium browsers render multi-channel RGB bezel refraction via the procedural SVG `<filter id="lg-refract">`, while WebGL renders refractive pill thumbs with chromatic dispersion on Now Playing sliders across all browsers.

## Quick Start

```sh
git clone git@github.com:jerryj6/sonoris.git
cd sonoris
./build.sh
open build/Sonoris.app
```

To run with fixture library data and procedural artwork (without touching `Music.app` or your personal library):

```sh
SONORIS_DEMO=1 build/Sonoris.app/Contents/MacOS/Sonoris
```

1. **Permissions:** Approve **Music Automation** and **Accessibility** in the Sonoris Setup window.
2. **Pair iPhone:** Scan the QR code or open `http://<mac-ip>:7777` and enter the 6-digit PIN.
3. **Install PWA:** In iPhone Safari, tap **Share → Add to Home Screen**.

See [`docs/DEPLOY.md`](docs/DEPLOY.md) for signing, Tailscale HTTPS Serve, and release packaging.

## Architecture

| Component | Purpose | Location |
| --- | --- | --- |
| `SonorisCore` | 22 curated EQ profiles and Smart Auto-EQ classifier | [`Sources/SonorisCore/`](Sources/SonorisCore/) |
| `SonorisApp` | SwiftUI MenuBarExtra and Setup / Devices / Now Playing host | [`Sources/Sonoris/SonorisApp.swift`](Sources/Sonoris/SonorisApp.swift) |
| `RelayCore` | Poll loop, multi-network discovery, Bonjour, device registry, unified queue, Smart Auto-EQ, `--demo` fixtures | [`Sources/Sonoris/RelayCore.swift`](Sources/Sonoris/RelayCore.swift) |
| `MusicController` | `ITLibrary` + AppleScript library bridge, MediaRemote artwork, AX catalog queuing, silent Manual EQ | [`Sources/Sonoris/MusicController.swift`](Sources/Sonoris/MusicController.swift) |
| `Server` | FlyingFox HTTP + `/ws` WebSocket server, PIN pairing, device auth | [`Sources/Sonoris/Server.swift`](Sources/Sonoris/Server.swift) |
| `Web` | Single-page Liquid Glass PWA (`index.html`, `app.css`, `app.js`, `sw.js`, `manifest.webmanifest`) | [`Web/`](Web/) |
| `tools` | Programmatic CoreGraphics icon + `.icon` bundle + `.icns` + PWA/ICO generator and asset inliner | [`tools/`](tools/) |

## API

All `/api/*` endpoints (except `POST /api/pair`), `/ws`, and `/art` require `?key=<token>` or `X-Sonoris-Key` and reject revoked `X-Device-Id` clients.

| Endpoint | Description |
| --- | --- |
| `POST /api/pair` | Exchange 6-digit `{ code, deviceId, pwa }` PIN for the access key |
| `GET /api/ping` | Health check and discovered `wifi`, `bonjour`, `tailscale`, `localhost` URLs |
| `GET /api/state` | Player snapshot, current track, unified queue, and Smart Auto-EQ state |
| `GET /api/library` | Library tracks and playlists (`?r=1` forces refresh) |
| `POST /api/refresh` | Force library re-index |
| `POST /api/control` | `{ action, value, key }` — `play pause playpause next previous seek volume mute shuffle repeat favorite` |
| `POST /api/play` | Start queue `{ key, ids, label }` or edit `{ key, mode: "next" \| "later" \| "remove" }` |
| `POST /api/queue/reorder` | Reorder Up Next queue item `{ from, to }` |
| `GET /api/search?q=` | Apple Music catalog song search via iTunes Search API |
| `POST /api/catalog` | Execute catalog action `{ mode: "play" \| "next" \| "later" \| "add", track }` |
| `GET, POST /api/eq` | Read or update EQ power, Smart Auto-EQ, preamp, band `1–10`, profile ID, or `action` (`"flatten"` \| `"rematch"`) |
| `GET, POST /api/airplay` | List Mac / AirPlay / Bluetooth speakers and switch active playback output |
| `GET /stream`, `GET /api/stream` | Live `48 kHz / 24-bit` uncompressed LPCM WAV stream (`ScreenCaptureKit`) from `Music.app` to mobile |
| `GET /api/devices` | List paired devices; `POST /api/devices/rename` and `POST /api/devices/revoke` manage access |
| `GET /art?pl=&id=&w=` | Resized JPEG artwork (`MediaRemote` → `ITLibrary` → iTunes Search → AppleScript) |
| `WS /ws` | Real-time state, position ticks, EQ updates, and library refresh events |

## License

Licensed under the **MIT License** ([`LICENSE`](LICENSE)).
