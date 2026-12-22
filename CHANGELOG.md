# Changelog

All notable changes to **Sonoris** are documented in this file.

## [1.1.0] - 2026-12-16

### Added
- **Guided Setup & Multi-Network Discovery:** Added zero-subprocess `Same Wi-Fi` LAN IPv4, Bonjour (`_sonoris._tcp`, `.local`), and `Tailscale` discovery alongside a 3-tab Setup, Devices, and Now Playing macOS window with Automation, Accessibility, and Screen Recording permission checks, **Copy Access Key**, **Launch at login**, and 6-digit PIN pairing (`POST /api/pair` with 2-minute grace window).
- **Connected Devices Panel:** Track paired browsers and installed PWAs with transport (`Wi-Fi`, `Tailscale`, `Localhost`), online status, inline rename, and persistent 1-click removal (`POST /api/devices/remove`).
- **22 Curated EQ Profiles & Smart Auto-EQ:** Added `SonorisCore` (`EQCatalog` + `SmartEQEngine`) scoring track genre, title/album acoustic cues, artist priors, and async iTunes genre enrichment, writing silently to `Music.app`'s Manual EQ slot.
- **Unified Library + Apple Music Catalog Queue:** Added Accessibility-driven catalog playback, Play Next, Play Last, Add to Library (`POST /api/catalog`), Clear Queue (`POST /api/queue/clear`), Up Next drag-to-reorder (`POST /api/queue/reorder`), and `ITLibrary` fast indexing with in-memory artwork caching.
- **Low-Latency Binary Audio Streaming & AirPlay Output:** Switch Mac / AirPlay / Bluetooth speakers (`GET`/`POST /api/airplay`, cached with optimistic updates), control real macOS CoreAudio system volume/mute, and stream `Music.app` audio to mobile over `/ws-audio` using **4:1 stereo IMA-ADPCM (`384 kbps`, 20 ms packets)** routed through `MediaStreamAudioDestinationNode` + `<audio>` for iOS background & Lock Screen playback (plus `48 kHz / 24-bit` WAV on `/stream`).
- **AutoMix & Crossfade Transitions:** Added `Off` / `Fade` (2–12 s) / `AutoMix` (genre-aware) transitions (`GET`/`POST /api/automix` + WS `cmd`).
- **Liquid Glass PWA & Performance Overhaul:**
  - Cut total codebase LOC by **>50%** with zero visual or feature downgrade.
  - Added `gzip` compression, `ETag`/`304` conditional caching, deduplicated `tracks[tid]` library schema with `hello.libVer` skip, bidirectional `/ws` command transport (`control`, `play`, `queue`, `eq`, `automix`), delta `qVer` queue pushes, compact `eq` pushes, deterministic FNV-1a artwork disk cache with ImageIO JPEG thumbnails, and zero-waterfall `boot()`.
  - Built demand-driven WebGL chromatic sliders, draggable morphing `#tab-lens` pill tab bar, progressive-blur headers, `#miniprog` progress hairline, desktop 2-column Now Playing layout, Shuffle/Repeat pills on Now Playing, scrolldown `#detailnavtitle`, `.detail-glow`, full hex + spectrum accent color picker (`--accent-ink`), chunked `Songs` rendering, and Add-to-Home-Screen-first pairing guidance.
- **Demo Mode (`--demo`):** Self-contained fixture library and procedural artwork for headless testing and screenshots without touching a local Music library.

### Fixed
- Fixed Xcode 16.4 (`macos-15`) SIL verification crash (`load_borrow $*Optional<Track>`) by isolating optimistic grace-window reconciliation into `applyGraceWindows(_:)`.
- Fixed `dialog.glass-regular` positioning, `.q-nav` layout, `#searchclear` jitter, `#eqpreamp` positive sign, `.eq-band input` `touch-action: none`, sidebar `data-cat` active state, and `#npairplay` indicator for external AirPlay outputs.
- Fixed live `Music.app` compilation grouping (`Various Artists`), custom playlist covers (`ca` / `__playlist__`), horizontal Favorites strip, smart playlist parity, and headless `ScreenCaptureKit` window fallback.

## [1.0.0] - 2026-10-17

### Added
- Initial macOS menu bar host (`FlyingFox` HTTP/WS server on `:7777`), `NSAppleScript` Music bridge, `MediaRemote` artwork pipeline, and mobile web remote.
