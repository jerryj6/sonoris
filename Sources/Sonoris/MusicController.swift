import Foundation
import AppKit
import ApplicationServices
import CoreAudio
import AudioToolbox
import iTunesLibrary

// MARK: - Models

struct TrackMeta: Codable, Sendable {
    var i: String       // persistent ID
    var n: String       // name
    var a: String       // artist
    var al: String      // album
    var aa: String      // album artist
    var d: Double       // duration seconds
    var tn: Int         // track number
    var dn: Int         // disc number
    var y: Int          // year
    var g: String       // genre
    var da: Double      // date added, epoch seconds (0 if unknown)
    var c: Bool = false // compilation album flag
}

struct PlaylistMeta: Codable, Sendable {
    var i: String       // persistent ID
    var n: String       // name
    var t: [String]     // track persistent IDs (within this playlist)
    var s: Bool = false // smart playlist flag
    var ca: Bool = false // custom or curated playlist artwork
}

struct CatalogMeta: Codable, Sendable {
    var id: String
    var n: String
    var a: String
    var al: String
    var d: Double
    var art: String
    var url: String
    var genre: String?
    var preview: String? = nil
}

struct AirPlayDeviceInfo: Codable, Sendable {
    var name: String
    var kind: String
    var selected: Bool
    var available: Bool
    var volume: Int
    var source: String = "airplay"
}

struct Track: Codable, Sendable {
    var id: String
    var playlistID: String
    var name: String
    var artist: String
    var album: String
    var albumArtist: String
    var genre: String
    var duration: Double
    var trackNumber: Int
    var discNumber: Int
    var favorited: Bool
}

enum PlayState: String, Codable, Sendable {
    case stopped, playing, paused, fastForwarding, rewinding, unknown
}

enum RepeatMode: String, Codable, Sendable { case off, one, all }

struct EQState: Codable, Sendable {
    var enabled: Bool
    var preamp: Double
    var bands: [Double]   // 10
    var preset: String    // active curated profile ID or "custom"
    var profileName: String
    var autoEQ: Bool
    var autoReason: String
}

struct PlayerSnapshot: Codable, Sendable {
    var connected: Bool
    var state: PlayState
    var position: Double
    var volume: Int
    var mute: Bool
    var shuffle: Bool
    var `repeat`: RepeatMode
    var track: Track?
    var eqEnabled: Bool
}

enum CatalogAction: String, Sendable {
    case play = "Play"
    case playNext = "Play Next"
    case addToLibrary = "Add to Library"
}

// MARK: - Controller

final class MusicController: @unchecked Sendable {
    static let shared = MusicController()
    private let `as` = AppleScript.shared

    let musicBundleID = "com.apple.Music"

    func isRunning() -> Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: musicBundleID).isEmpty == false
    }

    func musicPID() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: musicBundleID).first?.processIdentifier
    }

    func ensureRunning() {
        if !isRunning() {
            _ = try? `as`.execute("tell application \"Music\" to launch")
        }
    }

    func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    // MARK: - Poll

    private static let fastHandlersScript = """
    on playLibTrack(tid)
        tell application "Music" to play (first track of library playlist 1 whose persistent ID is tid)
    end playLibTrack

    on playPlaylistTrack(pid, tid)
        tell application "Music"
            try
                set pl to first playlist whose persistent ID is pid
                play (first track of pl whose persistent ID is tid)
            on error
                play (first track of library playlist 1 whose persistent ID is tid)
            end try
        end tell
    end playPlaylistTrack

    on seekTo(sec)
        tell application "Music" to set player position to sec
    end seekTo

    on setMusicSoundVolume(v)
        tell application "Music" to set sound volume to v
    end setMusicSoundVolume

    on setFavCurrent(flag)
        tell application "Music" to set favorited of current track to flag
    end setFavCurrent

    on setShuffleFlag(flag)
        tell application "Music" to set shuffle enabled to flag
    end setShuffleFlag

    on setRepeatMode(modeInt)
        tell application "Music"
            if modeInt is 1 then
                set song repeat to one
            else if modeInt is 2 then
                set song repeat to all
            else
                set song repeat to off
            end if
        end tell
    end setRepeatMode
    """

    private static let pollScript = """
    tell application "Music"
        set out to {}
        try
            set s to player state
        on error
            return "stopped"
        end try
        try
            set pos to player position
        on error
            set pos to 0
        end try
        try
            set sh to shuffle enabled
        on error
            set sh to false
        end try
        try
            set rp to song repeat
        on error
            set rp to missing value
        end try
        try
            set eqOn to EQ enabled
        on error
            set eqOn to false
        end try
        set out to {s, pos, sh, rp, eqOn}
        try
            set t to current track
            set g to ""
            try
                set g to genre of t
            end try
            set out to out & {persistent ID of t, name of t, artist of t, album of t, album artist of t, duration of t, track number of t, disc number of t, g}
        on error
            set out to out & {"", "", "", "", "", 0, 0, 0, ""}
        end try
        try
            set out to out & {persistent ID of current playlist}
        on error
            set out to out & {""}
        end try
        try
            set out to out & {favorited of current track}
        on error
            set out to out & {false}
        end try
        return out
    end tell
    """

    // MARK: - Sub-millisecond CoreAudio System Volume & Mute

    private func defaultOutputDeviceID() -> AudioDeviceID {
        var dev = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        return dev
    }

    func systemVolume() -> (volume: Int, muted: Bool)? {
        let dev = defaultOutputDeviceID()
        guard dev != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        var volAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var vol: Float32 = 0
        var volSize = UInt32(MemoryLayout<Float32>.size)
        let volOK = AudioObjectGetPropertyData(dev, &volAddr, 0, nil, &volSize, &vol) == noErr
        let pct = volOK ? max(0, min(100, Int((vol * 100.0).rounded()))) : 50

        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var muted: UInt32 = 0
        var muteSize = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectGetPropertyData(dev, &muteAddr, 0, nil, &muteSize, &muted) != noErr {
            muteAddr.mElement = 1
            _ = AudioObjectGetPropertyData(dev, &muteAddr, 0, nil, &muteSize, &muted)
        }
        return (pct, muted != 0)
    }

    @discardableResult
    func setSystemVolume(_ v: Int) -> Bool {
        let dev = defaultOutputDeviceID()
        guard dev != AudioDeviceID(kAudioObjectUnknown) else { return false }
        let clamped = max(0, min(100, v))
        var f = Float32(clamped) / 100.0
        let size = UInt32(MemoryLayout<Float32>.size)
        var volAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectSetPropertyData(dev, &volAddr, 0, nil, size, &f) == noErr else { return false }
        if clamped > 0 { _ = setSystemMute(false) }
        return true
    }

    @discardableResult
    func setSystemMute(_ m: Bool) -> Bool {
        let dev = defaultOutputDeviceID()
        guard dev != AudioDeviceID(kAudioObjectUnknown) else { return false }
        var val: UInt32 = m ? 1 : 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectSetPropertyData(dev, &addr, 0, nil, size, &val) == noErr { return true }
        addr.mElement = 1
        return AudioObjectSetPropertyData(dev, &addr, 0, nil, size, &val) == noErr
    }

    func poll() -> PlayerSnapshot {
        let sysVol = systemVolume()
        guard isRunning() else {
            return PlayerSnapshot(connected: false, state: .stopped, position: 0,
                                  volume: sysVol?.volume ?? 0, mute: sysVol?.muted ?? false,
                                  shuffle: false, repeat: .off,
                                  track: nil, eqEnabled: false)
        }
        var snap = PlayerSnapshot(connected: true, state: .stopped, position: 0,
                                  volume: sysVol?.volume ?? 0, mute: sysVol?.muted ?? false,
                                  shuffle: false, repeat: .off,
                                  track: nil, eqEnabled: false)
        do {
            let d = try `as`.executeBackground(Self.pollScript, cacheable: true, label: "as.poll")
            if let s = d.stringValue, s == "stopped" {
                snap.state = .stopped; snap.connected = true
                return snap
            }
            let stateCode = AppleScript.code(d, at: 1)
            switch AppleScript.osTypeString(stateCode ?? 0) {
            case "kPSP": snap.state = .playing
            case "kPSp": snap.state = .paused
            case "kPSF": snap.state = .fastForwarding
            case "kPSR": snap.state = .rewinding
            default: snap.state = .stopped
            }
            snap.position = AppleScript.double(d, at: 2) ?? 0
            snap.shuffle = AppleScript.bool(d, at: 3) ?? false
            switch AppleScript.osTypeString(AppleScript.code(d, at: 4) ?? 0) {
            case "kRp1": snap.repeat = .one
            case "kAll": snap.repeat = .all
            default: snap.repeat = .off
            }
            snap.eqEnabled = AppleScript.bool(d, at: 5) ?? false

            let tid = AppleScript.string(d, at: 6) ?? ""
            if !tid.isEmpty {
                snap.track = Track(
                    id: tid,
                    playlistID: AppleScript.string(d, at: 15) ?? "",
                    name: AppleScript.string(d, at: 7) ?? "",
                    artist: AppleScript.string(d, at: 8) ?? "",
                    album: AppleScript.string(d, at: 9) ?? "",
                    albumArtist: AppleScript.string(d, at: 10) ?? "",
                    genre: AppleScript.string(d, at: 14) ?? "",
                    duration: AppleScript.double(d, at: 11) ?? 0,
                    trackNumber: AppleScript.int(d, at: 12) ?? 0,
                    discNumber: AppleScript.int(d, at: 13) ?? 0,
                    favorited: AppleScript.bool(d, at: 16) ?? false)
            }
        } catch {
            snap.connected = false
        }
        return snap
    }

    // MARK: - Controls

    private func tell(_ body: String, cacheable: Bool = false) throws {
        _ = try `as`.execute("tell application \"Music\"\n\(body)\nend tell", priority: true, cacheable: cacheable)
    }

    func playpause() throws { try tell("playpause", cacheable: true) }
    func next() throws { try tell("next track", cacheable: true) }
    func previous() throws { try tell("previous track", cacheable: true) }
    func play() throws { try tell("play", cacheable: true) }
    func pause() throws { try tell("pause", cacheable: true) }
    func seek(_ seconds: Double) throws {
        let s = max(0, seconds)
        _ = try `as`.callHandler("seekTo", args: [NSAppleEventDescriptor(double: s)], inSource: Self.fastHandlersScript, priority: true)
    }
    func setVolume(_ v: Int) throws {
        let clamped = max(0, min(100, v))
        if setSystemVolume(clamped) {
            return
        }
        let unmute = clamped > 0 ? " without output muted" : ""
        _ = try `as`.execute("set volume output volume \(clamped)\(unmute)", label: "as.setVolume")
    }
    func setMusicSoundVolume(_ v: Int) throws {
        let clamped = max(0, min(100, v))
        _ = try `as`.callHandler("setMusicSoundVolume", args: [NSAppleEventDescriptor(int32: Int32(clamped))], inSource: Self.fastHandlersScript, priority: false)
    }
    func setMute(_ m: Bool) throws {
        if setSystemMute(m) { return }
        _ = try `as`.execute("set volume \(m ? "with" : "without") output muted", label: "as.setMute")
    }
    func setFavorite(_ f: Bool) throws {
        _ = try `as`.callHandler("setFavCurrent", args: [NSAppleEventDescriptor(boolean: f)], inSource: Self.fastHandlersScript, priority: true)
    }

    func setFavorite(trackID: String, inPlaylist playlistID: String, _ f: Bool) throws {
        let safeID = trackID.replacingOccurrences(of: "\"", with: "")
        if playlistID == "library" || playlistID.isEmpty {
            try tell("set favorited of (first track of library playlist 1 whose persistent ID is \"\(safeID)\") to \(f)")
        } else {
            let safeP = playlistID.replacingOccurrences(of: "\"", with: "")
            try tell("set favorited of (first track of (first playlist whose persistent ID is \"\(safeP)\") whose persistent ID is \"\(safeID)\") to \(f)")
        }
    }

    func setShuffle(_ s: Bool) throws {
        _ = try `as`.callHandler("setShuffleFlag", args: [NSAppleEventDescriptor(boolean: s)], inSource: Self.fastHandlersScript, priority: true)
    }

    func setRepeat(_ r: RepeatMode) throws {
        let modeInt: Int32
        switch r {
        case .off: modeInt = 0
        case .one: modeInt = 1
        case .all: modeInt = 2
        }
        _ = try `as`.callHandler("setRepeatMode", args: [NSAppleEventDescriptor(int32: modeInt)], inSource: Self.fastHandlersScript, priority: true)
    }

    func playTrack(id: String, inPlaylist playlistID: String) throws {
        let safeID = id.replacingOccurrences(of: "\"", with: "")
        if playlistID == "library" || playlistID.isEmpty {
            _ = try `as`.callHandler(
                "playLibTrack",
                args: [NSAppleEventDescriptor(string: safeID)],
                inSource: Self.fastHandlersScript,
                priority: true
            )
        } else {
            let safeP = playlistID.replacingOccurrences(of: "\"", with: "")
            _ = try `as`.callHandler(
                "playPlaylistTrack",
                args: [NSAppleEventDescriptor(string: safeP), NSAppleEventDescriptor(string: safeID)],
                inSource: Self.fastHandlersScript,
                priority: true
            )
        }
    }

    func openLocation(_ url: String) throws {
        let safe = url.replacingOccurrences(of: "\"", with: "")
        try tell("open location \"\(safe)\"")
    }

    func playStreamURL(_ url: String) throws {
        try openLocation(url)
    }

    // MARK: - Catalog Track Playback & Queuing via AX

    /// Drives Music.app's catalog detail page to execute Play / Play Next / Add to Library
    /// for any Apple Music catalog track URL (not yet in the user's library).
    func performCatalogAction(url rawURL: String, trackName: String, action: CatalogAction) -> Bool {
        guard isAccessibilityTrusted(prompt: false) else {
            NSLog("[Sonoris] Catalog action skipped: Accessibility permission not granted")
            return false
        }
        ensureRunning()
        guard let pid = musicPID() else { return false }

        let musicURL = rawURL.replacingOccurrences(of: "https://music.apple.com", with: "music://music.apple.com")
        let prevFront = NSWorkspace.shared.frontmostApplication

        do {
            try openLocation(musicURL)
        } catch {
            NSLog("[Sonoris] openLocation failed: \(error)")
            return false
        }

        // Bring Music forward briefly so AXMenu coordinates are valid and clickable
        let musicApp = NSRunningApplication(processIdentifier: pid)
        musicApp?.activate()
        usleep(450_000)

        defer {
            if let prevFront, prevFront.processIdentifier != pid {
                prevFront.activate()
            }
        }

        let appEl = AXUIElementCreateApplication(pid)
        let deadline = Date().addingTimeInterval(5.5)
        var targetMoreBtn: AXUIElement? = nil
        var targetPlayBtn: AXUIElement? = nil

        while Date() < deadline {
            if let wins = axAttr(appEl, kAXWindowsAttribute) as? [AXUIElement] {
                for w in wins {
                    if let row = findTrackRow(in: w, trackName: trackName) {
                        targetMoreBtn = findAXElement(in: row, role: "AXButton", desc: "More")
                        targetPlayBtn = findAXElement(in: row, role: "AXButton", desc: "Play")
                        if targetMoreBtn != nil || targetPlayBtn != nil { break }
                    }
                }
            }
            if targetMoreBtn != nil || targetPlayBtn != nil { break }
            usleep(250_000)
        }

        // Fast path for direct Play if the highlighted row already exposes a Play button
        if action == .play, let playBtn = targetPlayBtn,
           let pt = axCenter(of: playBtn) {
            clickAt(pt)
            usleep(200_000)
            return true
        }

        guard let moreBtn = targetMoreBtn, let moreCenter = axCenter(of: moreBtn) else {
            NSLog("[Sonoris] Catalog track row not found in Music.app for '\(trackName)'")
            return false
        }

        clickAt(moreCenter)
        usleep(450_000)

        let menuItemTitle = action.rawValue
        var clicked = false
        for _ in 0..<6 {
            if let item = findMenuItem(in: moreBtn, title: menuItemTitle)
                ?? (axAttr(appEl, kAXWindowsAttribute) as? [AXUIElement])?
                    .lazy
                    .compactMap({ self.findMenuItem(in: $0, title: menuItemTitle) })
                    .first {
                let err = AXUIElementPerformAction(item, kAXPressAction as CFString)
                if err == .success {
                    clicked = true
                } else if let pt = axCenter(of: item) {
                    clickAt(pt)
                    clicked = true
                }
                break
            }
            usleep(150_000)
        }

        if !clicked {
            // Dismiss any stray menu cleanly
            postEscape()
        }
        return clicked
    }

    private func axAttr(_ el: AXUIElement, _ key: String) -> AnyObject? {
        var val: AnyObject?
        AXUIElementCopyAttributeValue(el, key as CFString, &val)
        return val
    }

    private func axCenter(of el: AXUIElement) -> CGPoint? {
        var posVal: AnyObject?
        var sizeVal: AnyObject?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posVal) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeVal) == .success else { return nil }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        if let pv = posVal { AXValueGetValue(pv as! AXValue, .cgPoint, &pt) }
        if let sv = sizeVal { AXValueGetValue(sv as! AXValue, .cgSize, &sz) }
        guard sz.width > 0, sz.height > 0 else { return nil }
        return CGPoint(x: pt.x + sz.width / 2.0, y: pt.y + sz.height / 2.0)
    }

    private func normTitle(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: #"\s*\(.*?\)\s*"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s*\[.*?\]\s*"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func findTrackRow(in root: AXUIElement, trackName: String, depth: Int = 0) -> AXUIElement? {
        if depth > 10 { return nil }
        let role = axAttr(root, kAXRoleAttribute) as? String ?? ""
        if role == "AXRow" {
            let target = trackName.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            let normTarget = normTitle(trackName)
            var matched = false
            func scanText(_ el: AXUIElement, _ d: Int) {
                if matched || d > 5 { return }
                if let v = axAttr(el, kAXValueAttribute) as? String {
                    let lv = v.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                    if lv == target || (!normTarget.isEmpty && normTitle(v) == normTarget) {
                        matched = true
                        return
                    }
                }
                if let kids = axAttr(el, kAXChildrenAttribute) as? [AXUIElement] {
                    for k in kids { scanText(k, d + 1) }
                }
            }
            scanText(root, 0)
            if matched { return root }
            return nil
        }
        if let kids = axAttr(root, kAXChildrenAttribute) as? [AXUIElement] {
            for k in kids.prefix(80) {
                if let found = findTrackRow(in: k, trackName: trackName, depth: depth + 1) { return found }
            }
        }
        return nil
    }

    private func findAXElement(in root: AXUIElement, role targetRole: String, desc targetDesc: String, depth: Int = 0) -> AXUIElement? {
        if depth > 6 { return nil }
        let role = axAttr(root, kAXRoleAttribute) as? String ?? ""
        let desc = axAttr(root, kAXDescriptionAttribute) as? String ?? ""
        if role == targetRole && desc.caseInsensitiveCompare(targetDesc) == .orderedSame {
            return root
        }
        if let kids = axAttr(root, kAXChildrenAttribute) as? [AXUIElement] {
            for k in kids {
                if let f = findAXElement(in: k, role: targetRole, desc: targetDesc, depth: depth + 1) { return f }
            }
        }
        return nil
    }

    private func findMenuItem(in root: AXUIElement, title: String, depth: Int = 0) -> AXUIElement? {
        if depth > 5 { return nil }
        let role = axAttr(root, kAXRoleAttribute) as? String ?? ""
        let t = axAttr(root, kAXTitleAttribute) as? String ?? ""
        if role == "AXMenuItem" && t.caseInsensitiveCompare(title) == .orderedSame {
            return root
        }
        if let kids = axAttr(root, kAXChildrenAttribute) as? [AXUIElement] {
            for k in kids {
                if let f = findMenuItem(in: k, title: title, depth: depth + 1) { return f }
            }
        }
        return nil
    }

    private func clickAt(_ pt: CGPoint) {
        CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(55_000)
        CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    private func postEscape() {
        CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true)?.post(tap: .cghidEventTap)
        usleep(30_000)
        CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: false)?.post(tap: .cghidEventTap)
    }

    // MARK: - Fast Library via ITLibrary (in-process, no AppleScript blocking)

    func fetchLibraryViaITLibrary() -> (tracks: [String: TrackMeta], libraryOrder: [String], playlists: [PlaylistMeta], libraryPID: String)? {
        let lib: ITLibrary
        do {
            lib = try ITLibrary(apiVersion: "1.1")
        } catch {
            NSLog("[Sonoris] ITLibrary unavailable (\(error)); falling back to AppleScript")
            return nil
        }
        var tracksMap: [String: TrackMeta] = [:]
        var libOrder: [String] = []
        var playlistsOut: [PlaylistMeta] = []
        var libPID = ""

        var itemMetaByID: [String: TrackMeta] = [:]
        itemMetaByID.reserveCapacity(lib.allMediaItems.count)

        for item in lib.allMediaItems {
            guard item.mediaKind == .kindSong else { continue }
            let pid = String(format: "%016llX", item.persistentID.uint64Value)
            let artist = item.artist?.name ?? ""
            if item.title.hasPrefix("mzaf_") && artist.isEmpty { continue }
            let meta = TrackMeta(
                i: pid,
                n: item.title,
                a: artist,
                al: item.album.title ?? "",
                aa: item.album.albumArtist ?? "",
                d: Double(item.totalTime) / 1000.0,
                tn: item.trackNumber,
                dn: item.album.discNumber,
                y: item.year,
                g: item.genre,
                da: item.addedDate?.timeIntervalSince1970 ?? 0,
                c: item.album.isCompilation
            )
            itemMetaByID[pid] = meta
        }

        let customArtIDs = playlistIDsWithArtwork()
        for pl in lib.allPlaylists {
            let pid = String(format: "%016llX", pl.persistentID.uint64Value)
            if pl.isMaster || pl.distinguishedKind == .kindMusic {
                if pl.isMaster { libPID = pid }
                if libOrder.isEmpty || pl.isMaster {
                    var order: [String] = []
                    for item in pl.items where item.mediaKind == .kindSong {
                        let tid = String(format: "%016llX", item.persistentID.uint64Value)
                        let key = "library|\(tid)"
                        if let m = itemMetaByID[tid] {
                            tracksMap[key] = m
                        }
                        order.append(key)
                    }
                    if pl.isMaster { libOrder = order }
                }
                continue
            }

            // Include user playlists + Favorite Songs (dk 52)
            let isUserOrFav = (pl.distinguishedKind == .kindNone || pl.distinguishedKind.rawValue == 52)
            guard isUserOrFav, !pl.items.isEmpty else { continue }
            let cleanName = pl.name
                .replacingOccurrences(of: "\u{200D}", with: "")
                .replacingOccurrences(of: "\u{200B}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = cleanName.isEmpty ? "Untitled Playlist" : pl.name

            var trackIDs: [String] = []
            trackIDs.reserveCapacity(pl.items.count)
            for item in pl.items where item.mediaKind == .kindSong {
                let tid = String(format: "%016llX", item.persistentID.uint64Value)
                let key = "\(pid)|\(tid)"
                if let m = itemMetaByID[tid] {
                    var copy = m
                    if copy.da == 0 {
                        copy.da = item.modifiedDate?.timeIntervalSince1970 ?? 0
                    }
                    tracksMap[key] = copy
                }
                trackIDs.append(tid)
            }
            if !trackIDs.isEmpty {
                playlistsOut.append(PlaylistMeta(
                    i: pid,
                    n: displayName,
                    t: trackIDs,
                    s: pl.distinguishedKind.rawValue == 52,
                    ca: customArtIDs.contains(pid)
                ))
            }
        }

        if libOrder.isEmpty {
            for (tid, m) in itemMetaByID {
                let key = "library|\(tid)"
                tracksMap[key] = m
                libOrder.append(key)
            }
        }
        guard !tracksMap.isEmpty else { return nil }
        return (tracksMap, libOrder, playlistsOut, libPID)
    }

    // MARK: - AppleScript Library Fallback

    private static func trackColsScript(ref: String) -> String {
        """
        use framework "Foundation"
        tell application "Music"
            set lib to \(ref)
            set i to persistent ID of every track of lib
            set n to name of every track of lib
            set ar to artist of every track of lib
            set al to album of every track of lib
            set aa to album artist of every track of lib
            set d to duration of every track of lib
            set tn to track number of every track of lib
            set dn to disc number of every track of lib
            set yr to year of every track of lib
            set g to genre of every track of lib
            try
                set da to date added of every track of lib
            on error
                set da to {}
            end try
            try
                set md to modification date of every track of lib
            on error
                set md to {}
            end try
            try
                set cmp to compilation of every track of lib
            on error
                set cmp to {}
            end try
        end tell
        set epoch to date "Thursday, January 1, 1970 at 12:00:00 AM"
        set das to {}
        set mds to {}
        repeat with x in da
            try
                set end of das to ((x as date) - epoch) as real
            on error
                set end of das to 0
            end try
        end repeat
        repeat with x in md
            try
                set end of mds to ((x as date) - epoch) as real
            on error
                set end of mds to 0
            end try
        end repeat
        if (count of das) is not (count of i) then
            set das to {}
            repeat (count of i) times
                set end of das to 0
            end repeat
        end if
        if (count of mds) is not (count of i) then
            set mds to {}
            repeat (count of i) times
                set end of mds to 0
            end repeat
        end if
        if (count of cmp) is not (count of i) then
            set cmp to {}
            repeat (count of i) times
                set end of cmp to false
            end repeat
        end if
        repeat with j from 1 to count of das
            if item j of das is 0 then set item j of das to item j of mds
        end repeat
        set cols to current application's NSArray's arrayWithArray:{i, n, ar, al, aa, d, tn, dn, yr, g, das, cmp}
        set dat to current application's NSJSONSerialization's dataWithJSONObject:cols options:0 |error|:(missing value)
        return (current application's NSString's alloc()'s initWithData:dat encoding:(current application's NSUTF8StringEncoding)) as text
        """
    }

    private func parseTrackCols(_ json: String) -> [TrackMeta] {
        guard let data = json.data(using: .utf8),
              let cols = try? JSONSerialization.jsonObject(with: data) as? [[Any]],
              cols.count >= 11 else { return [] }
        func s(_ v: Any) -> String { (v as? String) ?? "" }
        func dbl(_ v: Any) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }
        func int(_ v: Any) -> Int { (v as? NSNumber)?.intValue ?? 0 }
        func bool(_ v: Any) -> Bool { (v as? NSNumber)?.boolValue ?? false }
        let hasCmp = cols.count >= 12
        var out: [TrackMeta] = []
        out.reserveCapacity(cols[0].count)
        for idx in cols[0].indices {
            let name = s(cols[1][idx])
            let artist = s(cols[2][idx])
            if name.hasPrefix("mzaf_") && artist.isEmpty { continue }
            out.append(TrackMeta(i: s(cols[0][idx]), n: name, a: artist,
                                 al: s(cols[3][idx]), aa: s(cols[4][idx]), d: dbl(cols[5][idx]),
                                 tn: int(cols[6][idx]), dn: int(cols[7][idx]), y: int(cols[8][idx]),
                                 g: s(cols[9][idx]), da: dbl(cols[10][idx]),
                                 c: hasCmp ? bool(cols[11][idx]) : false))
        }
        return out
    }

    func fetchLibraryViaAppleScript() -> (tracks: [String: TrackMeta], libraryOrder: [String], playlists: [PlaylistMeta], libraryPID: String)? {
        guard isRunning() else { return nil }
        let libPID = libraryPlaylistID() ?? ""
        let libTracks: [TrackMeta] = {
            guard let d = try? `as`.execute(Self.trackColsScript(ref: "library playlist 1")) else { return [] }
            return parseTrackCols(d.stringValue ?? "")
        }()

        let plScript = """
        use framework "Foundation"
        tell application "Music"
            set ns to name of every playlist
            set ps to persistent ID of every playlist
            set ks to {}
            set sms to {}
            repeat with p in (get every playlist)
                try
                    set end of ks to (special kind of p as string)
                on error
                    set end of ks to "special"
                end try
                try
                    set end of sms to (smart of p)
                on error
                    set end of sms to false
                end try
            end repeat
        end tell
        set cols to current application's NSArray's arrayWithArray:{ns, ps, ks, sms}
        set dat to current application's NSJSONSerialization's dataWithJSONObject:cols options:0 |error|:(missing value)
        return (current application's NSString's alloc()'s initWithData:dat encoding:(current application's NSUTF8StringEncoding)) as text
        """
        var playlistsOut: [PlaylistMeta] = []
        if let d = try? `as`.execute(plScript),
           let data = (d.stringValue ?? "").data(using: .utf8),
           let cols = try? JSONSerialization.jsonObject(with: data) as? [[Any]],
           cols.count == 4 {
            for idx in cols[0].indices {
                let rawName = (cols[0][idx] as? String) ?? ""
                let pid = (cols[1][idx] as? String) ?? ""
                let kind = (cols[2][idx] as? String) ?? "special"
                let isSmart = (cols[3][idx] as? NSNumber)?.boolValue ?? false
                guard (kind == "none" || rawName == "Favorite Songs"), !pid.isEmpty else { continue }
                let clean = rawName
                    .replacingOccurrences(of: "\u{200D}", with: "")
                    .replacingOccurrences(of: "\u{200B}", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                playlistsOut.append(PlaylistMeta(i: pid, n: clean.isEmpty ? "Untitled Playlist" : rawName, t: [], s: isSmart))
            }
        }

        var tracksMap: [String: TrackMeta] = [:]
        var libOrder: [String] = []
        for t in libTracks {
            let k = "library|\(t.i)"
            tracksMap[k] = t
            libOrder.append(k)
        }
        for i in playlistsOut.indices {
            let pid = playlistsOut[i].i.replacingOccurrences(of: "\"", with: "")
            guard let d = try? `as`.execute(Self.trackColsScript(ref: "first playlist whose persistent ID is \"\(pid)\"")) else { continue }
            let metas = parseTrackCols(d.stringValue ?? "")
            playlistsOut[i].t = metas.map(\.i)
            for m in metas {
                tracksMap["\(playlistsOut[i].i)|\(m.i)"] = m
            }
            usleep(25_000)
        }
        playlistsOut = playlistsOut.filter { !$0.t.isEmpty }
        return (tracksMap, libOrder, playlistsOut, libPID)
    }

    func itLibraryArtwork(trackID: String) -> Data? {
        guard let lib = try? ITLibrary(apiVersion: "1.1"),
              let pidVal = UInt64(trackID, radix: 16) else { return nil }
        for item in lib.allMediaItems {
            if item.persistentID.uint64Value == pidVal {
                return item.artwork?.imageData
            }
        }
        return nil
    }

    func libraryPlaylistID() -> String? {
        guard isRunning() else { return nil }
        return try? `as`.execute(
            "tell application \"Music\"\nreturn persistent ID of library playlist 1\nend tell"
        ).stringValue
    }

    // MARK: - Artwork (AppleScript fallback)

    enum ArtFormat: String { case jpeg, png, pict, tiff, unknown }

    func artworkData(trackRef: String) -> (Data, ArtFormat)? {
        guard isRunning() else { return nil }
        let script = """
        tell application "Music"
            try
                set a to artwork 1 of \(trackRef)
                return {raw data of a, format of a}
            on error
                return missing value
            end try
        end tell
        """
        do {
            let d = try `as`.executeBackground(script, cacheable: false)
            guard let data = d.atIndex(1)?.data, !data.isEmpty else { return nil }
            var fmt: ArtFormat = .unknown
            if let code = AppleScript.code(d, at: 2) {
                switch AppleScript.osTypeString(code) {
                case "JPEG": fmt = .jpeg
                case "PNG ": fmt = .png
                case "PICT": fmt = .pict
                case "TIFF": fmt = .tiff
                default: fmt = .unknown
                }
            }
            if fmt == .unknown {
                if data.count > 2, data[0] == 0xFF, data[1] == 0xD8 { fmt = .jpeg }
                else if data.count > 4, data[0] == 0x89, data[1] == 0x50 { fmt = .png }
                else { fmt = .jpeg }
            }
            return (data, fmt)
        } catch { return nil }
    }

    func artwork(forTrackID pid: String, inPlaylist playlistID: String) -> (Data, ArtFormat)? {
        let safeID = pid.replacingOccurrences(of: "\"", with: "")
        if playlistID == "library" || playlistID.isEmpty {
            return artworkData(trackRef: "first track of library playlist 1 whose persistent ID is \"\(safeID)\"")
        }
        let safeP = playlistID.replacingOccurrences(of: "\"", with: "")
        return artworkData(trackRef: "first track of (first playlist whose persistent ID is \"\(safeP)\") whose persistent ID is \"\(safeID)\"")
    }

    func playlistArtwork(forPlaylistID pid: String) -> (Data, ArtFormat)? {
        let safeP = pid.replacingOccurrences(of: "\"", with: "")
        return artworkData(trackRef: "(first playlist whose persistent ID is \"\(safeP)\")")
    }

    func playlistIDsWithArtwork() -> Set<String> {
        guard isRunning() else { return [] }
        let script = """
        tell application "Music"
            set out to {}
            repeat with p in user playlists
                try
                    set a to artwork 1 of p
                    set end of out to (persistent ID of p as text)
                end try
            end repeat
            return out
        end tell
        """
        guard let d = try? `as`.executeBackground(script, cacheable: true) else { return [] }
        var ids = Set<String>()
        let n = d.numberOfItems
        if n > 0 {
            for idx in 1...n {
                if let s = d.atIndex(idx)?.stringValue, !s.isEmpty {
                    ids.insert(s)
                }
            }
        }
        return ids
    }

    // MARK: - CoreAudio System Output & Music.app AirPlay Devices

    private func coreAudioOutputDevices() -> [(id: AudioDeviceID, name: String, kind: String, isDefault: Bool)] {
        let sys = AudioObjectID(kAudioObjectSystemObject)
        var devAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(sys, &devAddr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else { return [] }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: AudioDeviceID(kAudioObjectUnknown), count: count)
        let getErr = deviceIDs.withUnsafeMutableBytes { buf in
            AudioObjectGetPropertyData(sys, &devAddr, 0, nil, &dataSize, buf.baseAddress!)
        }
        guard getErr == noErr else { return [] }

        var defaultDev = AudioDeviceID(kAudioObjectUnknown)
        var defSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(sys, &defAddr, 0, nil, &defSize, &defaultDev)

        var out: [(id: AudioDeviceID, name: String, kind: String, isDefault: Bool)] = []
        for devID in deviceIDs where devID != AudioDeviceID(kAudioObjectUnknown) {
            var streamAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(devID, &streamAddr, 0, nil, &streamSize) == noErr,
                  streamSize > 0 else { continue }
            let rawBuf = UnsafeMutableRawPointer.allocate(byteCount: max(1, Int(streamSize)), alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { rawBuf.deallocate() }
            guard AudioObjectGetPropertyData(devID, &streamAddr, 0, nil, &streamSize, rawBuf) == noErr else { continue }
            let abl = UnsafeMutableAudioBufferListPointer(rawBuf.assumingMemoryBound(to: AudioBufferList.self))
            let outChannels = abl.reduce(0) { $0 + Int($1.mNumberChannels) }
            guard outChannels > 0 else { continue }

            var nameAddr = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var cfName: Unmanaged<CFString>?
            var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            let nameErr = withUnsafeMutablePointer(to: &cfName) { ptr in
                AudioObjectGetPropertyData(devID, &nameAddr, 0, nil, &nameSize, ptr)
            }
            let name = (nameErr == noErr ? (cfName?.takeRetainedValue() as String?) : nil)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !name.isEmpty else { continue }

            var transport: UInt32 = 0
            var trSize = UInt32(MemoryLayout<UInt32>.size)
            var trAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectGetPropertyData(devID, &trAddr, 0, nil, &trSize, &transport)

            let kind: String
            switch transport {
            case kAudioDeviceTransportTypeBuiltIn: kind = "Built-in Speaker"
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: kind = "Bluetooth"
            case kAudioDeviceTransportTypeUSB: kind = "USB Audio"
            case kAudioDeviceTransportTypeAirPlay: kind = "AirPlay"
            case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: kind = "Display Audio"
            default: kind = "Speaker"
            }

            out.append((id: devID, name: name, kind: kind, isDefault: devID == defaultDev))
        }
        return out
    }

    @discardableResult
    private func setCoreAudioDefaultOutput(deviceID: AudioDeviceID) -> Bool {
        var devID = deviceID
        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defAddr, 0, nil, size, &devID) == noErr
    }

    func airPlayDevices() -> [AirPlayDeviceInfo] {
        let sysDevices = coreAudioOutputDevices()
        var apList: [AirPlayDeviceInfo] = []
        if isRunning() {
            let script = """
            use framework "Foundation"
            tell application "Music"
                set rows to {}
                repeat with d in (every AirPlay device)
                    try
                        set nm to (name of d) as text
                        set kd to (kind of d as text)
                        set sel to (selected of d)
                        set ava to (available of d)
                        set vol to (sound volume of d)
                        set end of rows to {nm, kd, sel, ava, vol}
                    end try
                end repeat
            end tell
            set dat to current application's NSJSONSerialization's dataWithJSONObject:rows options:0 |error|:(missing value)
            return (current application's NSString's alloc()'s initWithData:dat encoding:(current application's NSUTF8StringEncoding)) as text
            """
            if let d = try? `as`.executeBackground(script, cacheable: true),
               let json = d.stringValue,
               let data = json.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[Any]] {
                apList = arr.compactMap { row in
                    guard row.count >= 5, let nm = row[0] as? String, !nm.isEmpty else { return nil }
                    return AirPlayDeviceInfo(
                        name: nm,
                        kind: (row[1] as? String) ?? "speaker",
                        selected: (row[2] as? NSNumber)?.boolValue ?? false,
                        available: (row[3] as? NSNumber)?.boolValue ?? true,
                        volume: (row[4] as? NSNumber)?.intValue ?? 100,
                        source: "airplay"
                    )
                }
            }
        }

        let externalAirPlaySelected = apList.contains { $0.selected && $0.kind.lowercased() != "computer" }
        var combined: [AirPlayDeviceInfo] = sysDevices.map { dev in
            AirPlayDeviceInfo(
                name: dev.name,
                kind: dev.kind,
                selected: !externalAirPlaySelected && dev.isDefault,
                available: true,
                volume: 100,
                source: "system"
            )
        }
        let sysNames = Set(combined.map { $0.name.lowercased() })
        for ap in apList {
            if !sysDevices.isEmpty && ap.kind.lowercased() == "computer" { continue }
            if sysNames.contains(ap.name.lowercased()) && ap.kind.lowercased() == "computer" { continue }
            combined.append(ap)
        }
        return combined
    }

    func setAirPlayDevice(name: String, selected: Bool, exclusive: Bool = false) throws {
        if let sys = coreAudioOutputDevices().first(where: { $0.name == name }) {
            _ = setCoreAudioDefaultOutput(deviceID: sys.id)
            if isRunning() {
                try? tell("""
                try
                    set compDev to (first AirPlay device whose kind is computer)
                    set current AirPlay devices to {compDev}
                end try
                """)
            }
            return
        }
        let safe = name.replacingOccurrences(of: "\"", with: "")
        if exclusive {
            try tell("""
            set targetDev to (first AirPlay device whose name is "\(safe)")
            set current AirPlay devices to {targetDev}
            """)
        } else {
            try tell("set selected of (first AirPlay device whose name is \"\(safe)\") to \(selected)")
        }
    }

    func setAirPlayVolume(name: String, volume: Int) throws {
        let safe = name.replacingOccurrences(of: "\"", with: "")
        let v = max(0, min(100, volume))
        try tell("set sound volume of (first AirPlay device whose name is \"\(safe)\") to \(v)")
    }

    // MARK: - EQ (Silent Manual Slot + Accessibility On/Off)

    func readEQ() -> (enabled: Bool, preamp: Double, bands: [Double])? {
        guard isRunning() else { return nil }
        let script = """
        tell application "Music"
            set m to EQ preset "Manual"
            return {EQ enabled, preamp of m, band 1 of m, band 2 of m, band 3 of m, band 4 of m, band 5 of m, band 6 of m, band 7 of m, band 8 of m, band 9 of m, band 10 of m}
        end tell
        """
        do {
            let d = try `as`.executeBackground(script, cacheable: true)
            let enabled = AppleScript.bool(d, at: 1) ?? false
            let preamp = AppleScript.double(d, at: 2) ?? 0
            let bands = (3...12).map { AppleScript.double(d, at: $0) ?? 0 }
            return (enabled, preamp, bands)
        } catch { return nil }
    }

    func setEQEnabled(_ on: Bool, ensureManual: Bool = false) throws {
        let directBody = ensureManual
            ? "set current EQ preset to EQ preset \"Manual\"\nset EQ enabled to \(on)"
            : "set EQ enabled to \(on)"
        if (try? tell(directBody)) != nil {
            return
        }
        guard isAccessibilityTrusted(prompt: false) else {
            throw ASErr.exec("Accessibility permission required to toggle Equalizer")
        }
        let selectManual = ensureManual ? """
            set pu to pop up button 1 of ew
            set curP to ""
            try
                set curP to value of attribute "AXValue" of pu
            end try
            if curP is not "Manual" then
                click pu
                delay 0.25
                click menu item "Manual" of menu 1 of pu
                delay 0.12
            end if
        """ : ""
        let script = """
        tell application "System Events" to tell process "Music"
            set opened to false
            if not (exists window "Equalizer") then
                click menu item "Equalizer" of menu 1 of menu bar item "Window" of menu bar 1
                delay 0.45
                set opened to true
            end if
            set ew to window "Equalizer"
            \(selectManual)
            set cb to checkbox 1 of ew
            if ((value of cb) as boolean) is not \(on) then click cb
            if opened then close ew
        end tell
        """
        _ = try `as`.execute(script)
    }

    func setEQBand(index: Int, value: Double) throws {
        let v = max(-12, min(12, value))
        if index == 0 {
            try tell("set preamp of EQ preset \"Manual\" to \(v)")
        } else {
            try tell("set band \(index) of EQ preset \"Manual\" to \(v)")
        }
    }

    func writeManual(preamp: Double, bands: [Double]) throws {
        guard bands.count == 10 else { return }
        let p = max(-12, min(12, preamp))
        let b = bands.map { max(-12, min(12, $0)) }
        try tell("""
        set m to EQ preset "Manual"
        set preamp of m to \(p)
        set band 1 of m to \(b[0])
        set band 2 of m to \(b[1])
        set band 3 of m to \(b[2])
        set band 4 of m to \(b[3])
        set band 5 of m to \(b[4])
        set band 6 of m to \(b[5])
        set band 7 of m to \(b[6])
        set band 8 of m to \(b[7])
        set band 9 of m to \(b[8])
        set band 10 of m to \(b[9])
        """)
    }

    func eqWindowState(openIfNeeded: Bool) -> (on: Bool, preset: String?)? {
        guard isRunning(), isAccessibilityTrusted(prompt: false) else { return nil }
        let open = openIfNeeded
            ? """
            click menu item "Equalizer" of menu 1 of menu bar item "Window" of menu bar 1
            delay 0.45
            """
            : "return missing value"
        let script = """
        tell application "System Events" to tell process "Music"
            if not (exists window "Equalizer") then
                \(open)
            end if
            set ew to window "Equalizer"
            set v to (value of checkbox 1 of ew) is 1
            set p to ""
            try
                set p to value of attribute "AXValue" of pop up button 1 of ew
            end try
            \(openIfNeeded ? "close ew" : "")
            return {v, p}
        end tell
        """
        do {
            let d = try `as`.execute(script)
            let on = AppleScript.bool(d, at: 1) ?? false
            let p = AppleScript.string(d, at: 2)
            return (on, p?.isEmpty == false ? p : nil)
        } catch { return nil }
    }
}
