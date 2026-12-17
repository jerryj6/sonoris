# Changelog

All notable changes to **Sonoris** are documented in this file.

## [1.1.0] - 2026-12-16

### Added
- **Guided Setup & Multi-Network Discovery:** Added `Same Wi-Fi` LAN IPv4, Bonjour (`_sonoris._tcp`, `.local`), and `Tailscale` discovery alongside a 3-tab Setup, Devices, and Now Playing macOS window with Automation and Accessibility permission checks and 6-digit PIN pairing (`POST /api/pair`).
- **Connected Devices Panel:** Track paired browsers and installed PWAs with transport (`Wi-Fi`, `Tailscale`, `Localhost`), online status, inline rename, and token revocation (`POST /api/devices/revoke`).
- **22 Curated EQ Profiles & Smart Auto-EQ:** Added `SonorisCore` (`EQCatalog` + `SmartEQEngine`) scoring track genre, title/album acoustic cues, artist priors, and async iTunes genre enrichment, writing silently to `Music.app`'s Manual EQ slot.
- **Unified Library + Apple Music Catalog Queue:** Added Accessibility-driven catalog playback, Play Next, Play Last, and Add to Library (`POST /api/catalog`), Up Next drag-to-reorder (`POST /api/queue/reorder`), and `ITLibrary` fast indexing with AppleScript fallback.
- **Liquid Glass PWA & Live Tuner:** Rebuilt the web client with floating pill navigation and drag-morphing refractive lens, progressive-blur headers, WebGL chromatic sliders, live SVG EQ frequency-response curve with **Flatten**, **Match Track**, and double-tap band zeroing, `Library` / `All + Playlists` scope toggle, 2×2 playlist mosaics with Smart badges and hero total durations, paused artwork spring scaling and horizontal swipe-to-skip in Now Playing, desktop keyboard shortcuts, customizable Home layout, appearance/accent themes, desktop Split View, collapsible iPhone install guide, and a live Liquid Glass Tuner in Settings.
- **Demo Mode (`--demo`):** Self-contained fixture library and procedural artwork for headless testing and screenshots without touching a local Music library.
- **AirPlay Output & Lossless `/stream`:** Switch Mac / AirPlay / Bluetooth playback outputs (`GET`/`POST /api/airplay`), control real macOS system volume/mute, and restream live `48 kHz / 24-bit` uncompressed LPCM WAV from `Music.app` to iPhone via `ScreenCaptureKit` (`/stream`).

### Fixed
- Served `index.html` and `favicon.ico` publicly so the PIN/key pairing gate and iOS Home Screen launches (`start_url: "/"`) work without returning raw `401` JSON.
- Fixed mobile bottom tab bar pointer capture blocking direct taps, full-width `#npseek` layout, bottom-up 10-band EQ fills, transport SVG strokes, and search across playlist-only tracks.
- Fixed live `Music.app` compilation album grouping (`Various Artists`), smart playlist parity (`Favorite Songs`), zero-clipping headroom across all 22 EQ curves, exact live curve detection (`Custom` fallback when sliders diverge), and replaced browser `prompt()` with a Liquid Glass `<dialog>` modal.

## [1.0.0] - 2026-10-17

### Added
- Initial macOS menu bar host (`FlyingFox` HTTP/WS server on `:7777`), `NSAppleScript` Music bridge, `MediaRemote` artwork pipeline, and mobile web remote.
