# Changelog

All notable changes to **Sonoris** are documented in this file.

## [2.0.0] - 2026-12-27

### Added
- **Native Zero-Dependency Studio Audio Engine (`AudioDSPEngine` + `CoreAudioTap`):** Uses macOS 26 `AudioHardwareCreateProcessTap` (`.mutedWhenTapped`) + private CoreAudio Aggregate Device to intercept `Music.app` in real-time 32-bit float stereo with zero external audio drivers or dependencies, simultaneously driving Mac output and 24-bit Lossless ALAC / FLAC iPhone streams.
- **Full 16-Band Parametric Equalizer:** Added a `10-Band` / `Parametric` studio EQ mode alongside all 42 Smart Auto-EQ profiles, with Peak, Low Shelf, High Shelf, HPF, and LPF filter types, log frequency (`20 Hz`–`20 kHz`), gain (`-15` to `+15 dB`), Q (`0.3`–`12`), live exact RBJ biquad curve graphing with draggable SVG control nodes, and a transparent soft-knee limiter.
- **Horizontal Landscape DJ Station & Electronic Beat Machine:** Rotating your phone horizontally on the Now tab (or tapping the DJ button) launches a full 3-column hardware DJ deck:
  - **Deck A (Live Apple Music):** 30-second rolling buffer for live Reverse / Jog Backspin, Vinyl Brake, BPM-synced Beat Stutter (`1/2`, `1/4`, `1/8`), and 3-band Isolator EQ kill switches (`HI`, `MID`, `LOW`).
  - **Center Mixer:** Interactive XY Resonant Filter Pad (LPF/HPF + Resonance + Latch), Tempo-Synced Echo + 1-tap Wash Out transition, Schroeder Stereo Reverb, Distortion/Bitcrusher, Stereo Flanger, and Equal-Power `A ↔ B` Crossfader.
  - **Deck B & Beats:** 1-tap `4B Loop` / `8B` seamless beat-loop freeze from live Apple Music to merge songs, local audio file loader (`MP3`, `M4A`, `WAV`, `FLAC`, `AIFF`) with 96-bar scrubbable waveform + speed/reverse/loop controls, 8-pad real-time Electronic Beat & SFX Synth (long-press any pad to load a custom sample), 16-step pattern sequencer (`House`, `Trap`, `DnB`), BPM Tap Tempo, and a 5-step interactive beginner DJ guide.
- **Native Apple Music Remote (DACP) Protocol (`DACPClient`):** Direct local DACP HTTP client (`_touch-able._tcp` / `_touch-remote._tcp`) with guided 4-digit PIN pairing from both macOS Setup and iPhone Settings for `< 2 ms` background in-place queue drag-reordering, jump, remove, and clear — zero focus stealing and zero popups even while `Music.app` is hidden.

### Fixed
- **Queue Preservation on Single-Song Play & Action Sheet:** Playing a single song from Search (or while an active queue exists) now plays that track immediately and continues into your existing queue instead of wiping it; renamed queue append action cleanly to **Add to queue**.
- **Eliminated 1-Second Lossless Stream Blips:** Replaced premature `3.8 s` hard-seek `drift_recover` cuts with smooth progressive playback-rate convergence (`1.0` / `1.008` / `1.02` / `1.04`) and hysteresis (`> 10.5 s` emergency ceiling only).
- **Accent Color Fidelity (Pastel & Light Mode):** Replaced linear `#000` darkening with HSL chroma-preserving contrast tuning (`--accent-ui` ≥ 3:1 for icons/tabs, pure `--accent-fill` with crisp dark ink on light pastel accents).
- **UI, Lyrics, EQ & Settings Polish:** Prevented iOS Safari viewport auto-zoom on search (`16px` inputs), raised Focus Mode `Up next` pill cleanly above `#tabbar`, aligned Live Lyrics cleanly at the top on song start (`0` gap above intro/verse 1), removed monospace styling from playlist `.dcap` subtitles, made EQ category chips `36px+` without scroll resets on tap, and persisted `Fade` vs `AutoMix` across toggling transitions off/on.
- **Performance & Footprint Hardening:** Lazy-allocated 13.12 MB DJ ring/FX buffers only when DJ mode activates, added an EQ-only fast DSP path, moved `freezeLoopToDeckB` peak scanning off the audio lock, eliminated per-frame Swift array allocations in 24-bit packing, single-allocation fMP4 fragment headers, off-MainActor artwork I/O/thumbnailing, album-deduplicated `ITLibrary` artwork cache, Tier-1 fast-path lyrics cancellation, full-hash asset ETags, WS-first PWA boot, discrete non-dragging seek-bar WebGL frames, CSS-composited DJ jog rotation, and stripped release Mach-O binary (`6.0 MB` → `2.6 MB`).

## [1.7.0] - 2026-12-27

### Added
- **24-bit ALAC & FLAC Lossless Streaming (`ManagedMediaSource`):** Extended `LosslessFMP4Encoder` to encode native 24-bit Apple Lossless (`ALAC`, 24-byte `ALACSpecificConfig`) alongside 24-bit `fLaC` (`44.1`–`192 kHz` Hi-Res) for hardware-decoded iOS Safari / WebKit streaming (`/ws-audio-alac`, `/ws-audio-flac`), with automatic failover to an off-main-thread `AudioWorklet` jitter-buffered PCM path (`/ws-audio-pcm`) and 24-bit WAV (`/stream`).
- **Zero-Popup Background Queue Engine:** Mirrors `Music.app`'s live `Continue Playing` queue natively for playlists and switches seamlessly to an instant in-place Conductor (`play t once true`) for drag-reordering, Play Next, Add to Queue, Clear/Undo Restore, and multi-track album/artist playback — eliminating floating Layer 101 menus and focus stealing (`0` focus steals, `0` popups, `< 10 ms` deep row swaps).
- **Per-Device Smart Auto-EQ:** Output tuning (`Auto`, `AirPods`, `Speaker`, `iPhone`, `Reference`) now resolves per connected device instead of hardcoding `iPhone` while streaming.
- **Honest iOS Streaming Volume Strip & macOS Menu Bar Polish:** Replaces the non-functional iOS HTMLAudio volume slider during native streaming with a clear hardware-volume + mute strip, adds silent menu-bar launch (`.defaultLaunchBehavior(.suppressed)`), scrubbable progress in the macOS popover, and two-step confirmations for destructive actions.

### Fixed
- **Lyrics Timing, Reset & Clear States:** Fixed 14+ zero-timestamp Apple Music static payloads being misclassified as synced (auto-evicts poisoned disk caches), added LRC `[offset:±ms]` and multi-timestamp support, tightened iTunes/LRCLIB duration matching (`<= 4.5 s`), added post-transition clock calibration for cloud-buffered tracks, cleared stale lyrics/chroma on stop or empty queue, fixed mid-song skip/jump/AutoMix races that opened lyrics several verses down, and removed double `streamLag` subtraction on the seek bar.
- **Honest Up Next Context Labels:** Shows `From <Playlist>` or `From <Album>` only when upcoming tracks genuinely match that playlist or album, falling back cleanly to `Playing next` for mixed or manual queues.
- **Performance, Motion & Visual Polish:** Eliminated layout shift (`0.000 CLS`) with frame-0 tabbar chrome, sped up AX queue lookups `12.5x–36x`, sped up EQ switching `10x`, fixed focus-mode FLIP distortion, enforced WCAG AA contrast across light/dark themes, and locked `LosslessFMP4Encoder` / MSE init segment protection.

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
