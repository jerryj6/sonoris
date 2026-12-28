import Foundation
import AppKit
import ApplicationServices
import CoreAudio
import AudioToolbox
import iTunesLibrary

struct TrackMeta: Codable, Sendable {
    var i, n, a, al, aa: String
    var d: Double
    var tn, dn, y: Int
    var g: String
    var da: Double
    var c: Bool = false
    var fav: Bool = false
    var sid: String = ""
}

struct PlaylistMeta: Codable, Sendable {
    var i, n: String
    var t: [String]
    var s: Bool = false
    var ca: Bool = false
}

struct CatalogMeta: Codable, Sendable {
    var id, n, a, al: String
    var d: Double
    var art, url: String
    var genre: String?
    var preview: String? = nil
}

struct AirPlayDeviceInfo: Codable, Sendable {
    var name, kind: String
    var selected, available: Bool
    var volume: Int
    var source: String = "airplay"
}

struct Track: Codable, Sendable {
    var id, playlistID, name, artist, album, albumArtist, genre: String
    var duration: Double
    var trackNumber, discNumber: Int
    var favorited: Bool
}

enum PlayState: String, Codable, Sendable { case stopped, playing, paused, fastForwarding, rewinding, unknown }
enum RepeatMode: String, Codable, Sendable { case off, one, all }

struct EQState: Codable, Sendable {
    var enabled: Bool
    var preamp: Double
    var bands: [Double]
    var preset, profileName: String
    var autoEQ: Bool
    var autoReason: String
}

struct PlayerSnapshot: Codable, Sendable {
    var connected: Bool
    var state: PlayState
    var position: Double
    var volume: Int
    var mute, shuffle: Bool
    var `repeat`: RepeatMode
    var track: Track?
    var eqEnabled: Bool
}

enum CatalogAction: String, Sendable {
    case play = "Play", playNext = "Play Next", addToQueue = "Add to Queue", addToLibrary = "Add to Library"
}

final class MusicController: @unchecked Sendable {
    static let shared = MusicController()
    private let `as` = AppleScript.shared
    private let musicBundleID = "com.apple.Music"
    private let artIndexLock = NSLock()
    private let axQueue = DispatchQueue(label: "com.sonoris.ax", qos: .userInitiated)
    private let bgLock = NSLock()
    private var bgBatchDepth = 0
    private var bgSavedState: (prevFront: NSRunningApplication?, wasActive: Bool, wasVisible: Bool)?
    private var itLibArtByID: [String: Data] = [:]

    private func runningMusicApp() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: musicBundleID).first
    }
    func isRunning() -> Bool { runningMusicApp() != nil }
    func musicPID() -> pid_t? { runningMusicApp()?.processIdentifier }
    func ensureRunning() {
        guard !isRunning() else { return }
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: musicBundleID) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            cfg.hides = true
            let sem = DispatchSemaphore(value: 0)
            NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { _, _ in sem.signal() }
            if sem.wait(timeout: .now() + 2.5) == .success, isRunning() { return }
        }
        _ = try? `as`.execute("tell application \"Music\" to launch", label: "as.launch")
    }

    private func isMusicLayer0Visible() -> Bool {
        let ws = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        return ws.contains { (($0[kCGWindowOwnerName as String] as? String) == "Music") && (($0[kCGWindowLayer as String] as? Int) == 0) }
    }

    private func isMusicTopLayer0() -> Bool {
        let ws = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        guard let first = ws.first(where: { ($0[kCGWindowLayer as String] as? Int) == 0 }) else { return false }
        return (first[kCGWindowOwnerName as String] as? String) == "Music"
    }

    private func musicPopupCount() -> Int {
        let ws = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        return ws.filter { (($0[kCGWindowOwnerName as String] as? String) == "Music") && (($0[kCGWindowLayer as String] as? Int) ?? 0) >= 100 }.count
    }

    private func hideMusicAndWait(maxMs: Int = 120) {
        guard let m = runningMusicApp() else { return }
        _ = m.hide()
        let steps = max(1, maxMs / 10)
        for _ in 0..<steps {
            if !isMusicLayer0Visible() { return }
            usleep(10_000)
        }
    }

    private func dismissAnyMusicMenus(near el: AXUIElement? = nil) {
        guard musicPopupCount() > 0 else { return }
        if let el, let menu = findAX(el, maxDepth: 3, pred: { self.axStr($0, kAXRoleAttribute) == "AXMenu" }) {
            _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
            usleep(35_000)
            return
        }
        if let pid = musicPID() {
            let app = AXUIElementCreateApplication(pid)
            for c in (ax(app, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(12) {
                if axStr(c, kAXRoleAttribute) == "AXMenu" {
                    _ = AXUIElementPerformAction(c, kAXCancelAction as CFString)
                }
            }
            usleep(35_000)
        }
    }

    private func shouldSuppressForeground() -> Bool {
        bgLock.lock()
        let active = bgSavedState?.wasActive ?? (runningMusicApp()?.isActive ?? false)
        bgLock.unlock()
        return !active
    }

    private func beginBackgroundBatch() {
        bgLock.lock()
        bgBatchDepth += 1
        if bgBatchDepth == 1 {
            let prev = NSWorkspace.shared.frontmostApplication
            let m = runningMusicApp()
            let wasActive = m?.isActive ?? false
            let wasVisible = isMusicLayer0Visible()
            bgSavedState = (prev, wasActive, wasVisible)
        }
        bgLock.unlock()
    }

    private func endBackgroundBatch(flushQueueUI: Bool = true, onUnhiddenFlush: (() -> Void)? = nil) {
        bgLock.lock()
        bgBatchDepth = max(0, bgBatchDepth - 1)
        guard bgBatchDepth == 0, let st = bgSavedState else {
            bgLock.unlock()
            return
        }
        bgSavedState = nil
        bgLock.unlock()

        guard !st.wasActive, let m = runningMusicApp() else {
            onUnhiddenFlush?()
            return
        }
        // Always unhide FIRST when flushing Continue Playing AX rows or restoring originally visible Music:
        // unhide() stays behind prevFront, commits hidden menu teardown (L101 -> 0), and refreshes Continue Playing AX rows.
        if flushQueueUI || st.wasVisible {
            usleep(35_000)
            _ = m.unhide()
            usleep(flushQueueUI ? 140_000 : 60_000)
        }
        dismissAnyMusicMenus()
        // Wait for Music.app's Continue Playing AX table to commit its update BEFORE re-hiding when Music started hidden.
        onUnhiddenFlush?()
        if !st.wasVisible {
            hideMusicAndWait(maxMs: 90)
        }
        // Safety invariant: Music must never end up above or stealing focus from the user's active app.
        let nowFrontID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if nowFrontID == musicBundleID || isMusicTopLayer0() {
            hideMusicAndWait(maxMs: 100)
            if st.wasVisible {
                usleep(40_000)
                _ = m.unhide()
                usleep(60_000)
            }
            if let pf = st.prevFront, pf.bundleIdentifier != musicBundleID,
               NSWorkspace.shared.frontmostApplication?.bundleIdentifier != pf.bundleIdentifier {
                _ = pf.activate()
            }
        }
    }

    /// Runs a multi-step queue operation with Music.app kept strictly in the background (single hide/restore lifecycle).
    func performBackgroundBatch(_ body: () -> Void) {
        beginBackgroundBatch()
        defer { endBackgroundBatch(flushQueueUI: true) }
        body()
    }
    func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary)
    }
    func probeAutomation() -> Bool {
        guard isRunning() else { return false }
        return (try? `as`.executeBackground("tell application \"Music\" to get name", cacheable: true, label: "as.probe")) != nil
    }

    private static let fastHandlersScript = """
    on playLibTrack(tid, onceFlag)
        tell application "Music"
            try
                play (first track of library playlist 1 whose persistent ID is tid) once onceFlag
            on error
                repeat with p in user playlists
                    try
                        set t to (first track of p whose persistent ID is tid)
                        play t once onceFlag
                        return
                    end try
                end repeat
            end try
        end tell
    end playLibTrack
    on playPlaylistTrack(pid, tid, onceFlag)
        tell application "Music"
            try
                set pl to (first playlist whose persistent ID is pid)
                set t to (first track of pl whose persistent ID is tid)
                if not onceFlag then
                    try
                        set curPID to persistent ID of current playlist
                    on error
                        set curPID to ""
                    end try
                    if curPID is not pid then
                        try
                            set view of front browser window to pl
                        end try
                    end if
                end if
                play t once onceFlag
            on error
                try
                    play (first track of library playlist 1 whose persistent ID is tid) once onceFlag
                on error
                    repeat with p in user playlists
                        try
                            set t to (first track of p whose persistent ID is tid)
                            play t once onceFlag
                            return
                        end try
                    end repeat
                end try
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
    on setRepeatMode(m)
        tell application "Music"
            if m is 1 then
                set song repeat to one
            else if m is 2 then
                set song repeat to all
            else
                set song repeat to off
            end if
        end tell
    end setRepeatMode
    """

    private static let fastPollScript = """
    tell application "Music"
        try
            set s to player state
        on error
            return "stopped"
        end try
        set pos to 0
        try
            set pos to player position
        end try
        set tid to ""
        try
            set tid to persistent ID of current track
        end try
        return {s, pos, tid}
    end tell
    """

    private static let pollScript = """
    tell application "Music"
        try
            set s to player state
        on error
            return "stopped"
        end try
        set pos to 0
        try
            set pos to player position
        end try
        set sh to false
        try
            set sh to shuffle enabled
        end try
        set rp to missing value
        try
            set rp to song repeat
        end try
        set eqOn to false
        try
            set eqOn to EQ enabled
        end try
        set out to {s, pos, sh, rp, eqOn}
        try
            set t to current track
            set p to properties of t
            set g to ""
            try
                set g to genre of p
            end try
            set favFlag to false
            try
                set favFlag to favorited of p
            end try
            set out to out & {persistent ID of p, name of p, artist of p, album of p, album artist of p, duration of p, track number of p, disc number of p, g}
        on error
            set favFlag to false
            set out to out & {"","","","","",0,0,0,""}
        end try
        try
            set out to out & {persistent ID of current playlist}
        on error
            set out to out & {""}
        end try
        return out & {favFlag}
    end tell
    """

    // MARK: - CoreAudio Volume & Output Devices

    func defaultOutputDeviceID() -> AudioDeviceID {
        var dev = AudioDeviceID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        return dev
    }

    func systemVolume() -> (volume: Int, muted: Bool)? {
        let dev = defaultOutputDeviceID()
        guard dev != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        var vol: Float32 = 0, vs = UInt32(MemoryLayout<Float32>.size)
        var va = AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        let pct = AudioObjectGetPropertyData(dev, &va, 0, nil, &vs, &vol) == noErr ? max(0, min(100, Int((vol * 100).rounded()))) : 50
        var m: UInt32 = 0, ms = UInt32(MemoryLayout<UInt32>.size)
        var ma = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        if AudioObjectGetPropertyData(dev, &ma, 0, nil, &ms, &m) != noErr { ma.mElement = 1; _ = AudioObjectGetPropertyData(dev, &ma, 0, nil, &ms, &m) }
        return (pct, m != 0)
    }

    @discardableResult func setSystemVolume(_ v: Int) -> Bool {
        let dev = defaultOutputDeviceID(); guard dev != AudioDeviceID(kAudioObjectUnknown) else { return false }
        let c = max(0, min(100, v)); var f = Float32(c) / 100.0
        var va = AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectSetPropertyData(dev, &va, 0, nil, UInt32(MemoryLayout<Float32>.size), &f) == noErr else { return false }
        if c > 0 { _ = setSystemMute(false) }
        return true
    }

    @discardableResult func setSystemMute(_ m: Bool) -> Bool {
        let dev = defaultOutputDeviceID(); guard dev != AudioDeviceID(kAudioObjectUnknown) else { return false }
        var val: UInt32 = m ? 1 : 0
        var ma = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        if AudioObjectSetPropertyData(dev, &ma, 0, nil, UInt32(MemoryLayout<UInt32>.size), &val) == noErr { return true }
        ma.mElement = 1
        return AudioObjectSetPropertyData(dev, &ma, 0, nil, UInt32(MemoryLayout<UInt32>.size), &val) == noErr
    }

    private func coreAudioOutputDevices() -> [(id: AudioDeviceID, name: String, kind: String, isDefault: Bool)] {
        let sys = AudioObjectID(kAudioObjectSystemObject)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var sz: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &sz) == noErr, sz > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: AudioDeviceID(kAudioObjectUnknown), count: Int(sz) / MemoryLayout<AudioDeviceID>.size)
        guard ids.withUnsafeMutableBytes({ AudioObjectGetPropertyData(sys, &addr, 0, nil, &sz, $0.baseAddress!) }) == noErr else { return [] }
        let def = defaultOutputDeviceID()
        var out: [(AudioDeviceID, String, String, Bool)] = []
        for id in ids where id != AudioDeviceID(kAudioObjectUnknown) {
            var sa = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            var ss: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &sa, 0, nil, &ss) == noErr, ss > 0 else { continue }
            let buf = UnsafeMutableRawPointer.allocate(byteCount: Int(ss), alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { buf.deallocate() }
            guard AudioObjectGetPropertyData(id, &sa, 0, nil, &ss, buf) == noErr else { continue }
            let chans = UnsafeMutableAudioBufferListPointer(buf.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
            guard chans > 0 else { continue }
            var na = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var cf: Unmanaged<CFString>?; var ns = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            let nOK = withUnsafeMutablePointer(to: &cf) { AudioObjectGetPropertyData(id, &na, 0, nil, &ns, $0) } == noErr
            let name = (nOK ? cf?.takeRetainedValue() as String? : nil)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !name.isEmpty else { continue }
            var tr: UInt32 = 0, ts = UInt32(MemoryLayout<UInt32>.size)
            var ta = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            _ = AudioObjectGetPropertyData(id, &ta, 0, nil, &ts, &tr)
            let kind: String
            switch tr {
            case kAudioDeviceTransportTypeBuiltIn: kind = "Built-in Speaker"
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: kind = "Bluetooth"
            case kAudioDeviceTransportTypeUSB: kind = "USB Audio"
            case kAudioDeviceTransportTypeAirPlay: kind = "AirPlay"
            case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: kind = "Display Audio"
            default: kind = "Speaker"
            }
            out.append((id, name, kind, id == def))
        }
        return out
    }

    // MARK: - Poll & Controls

    /// Ultra-lightweight steady-state poll (~15 ms): fetches state, position, track ID, and exact midpoint capture timestamp.
    func fastPoll() -> (connected: Bool, state: PlayState, position: Double, posTsMs: Double, trackID: String, volume: Int, muted: Bool) {
        let sv = systemVolume()
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        guard isRunning() else { return (false, .stopped, 0, nowMs, "", sv?.volume ?? 0, sv?.muted ?? false) }
        do {
            let t0 = Date().timeIntervalSince1970
            let d = try `as`.executeBackground(Self.fastPollScript, cacheable: true, label: "as.fastPoll")
            let midMs = ((t0 + Date().timeIntervalSince1970) * 0.5) * 1000.0
            if d.stringValue == "stopped" { return (true, .stopped, 0, midMs, "", sv?.volume ?? 0, sv?.muted ?? false) }
            let st: PlayState
            switch AppleScript.osTypeString(AppleScript.code(d, at: 1) ?? 0) {
            case "kPSP": st = .playing
            case "kPSp": st = .paused
            case "kPSF": st = .fastForwarding
            case "kPSR": st = .rewinding
            default: st = .stopped
            }
            return (true, st, AppleScript.double(d, at: 2) ?? 0, midMs, AppleScript.string(d, at: 3) ?? "", sv?.volume ?? 0, sv?.muted ?? false)
        } catch {
            return (false, .stopped, 0, nowMs, "", sv?.volume ?? 0, sv?.muted ?? false)
        }
    }

    func poll() -> (snapshot: PlayerSnapshot, posTsMs: Double) {
        let sv = systemVolume()
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        guard isRunning() else {
            return (PlayerSnapshot(connected: false, state: .stopped, position: 0, volume: sv?.volume ?? 0, mute: sv?.muted ?? false, shuffle: false, repeat: .off, track: nil, eqEnabled: false), nowMs)
        }
        var snap = PlayerSnapshot(connected: true, state: .stopped, position: 0, volume: sv?.volume ?? 0, mute: sv?.muted ?? false, shuffle: false, repeat: .off, track: nil, eqEnabled: false)
        var midMs = nowMs
        do {
            let t0 = Date().timeIntervalSince1970
            let d = try `as`.executeBackground(Self.pollScript, cacheable: true, label: "as.poll")
            midMs = ((t0 + Date().timeIntervalSince1970) * 0.5) * 1000.0
            if d.stringValue == "stopped" { return (snap, midMs) }
            switch AppleScript.osTypeString(AppleScript.code(d, at: 1) ?? 0) {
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
                snap.track = Track(id: tid, playlistID: AppleScript.string(d, at: 15) ?? "",
                                   name: AppleScript.string(d, at: 7) ?? "", artist: AppleScript.string(d, at: 8) ?? "",
                                   album: AppleScript.string(d, at: 9) ?? "", albumArtist: AppleScript.string(d, at: 10) ?? "",
                                   genre: AppleScript.string(d, at: 14) ?? "", duration: AppleScript.double(d, at: 11) ?? 0,
                                   trackNumber: AppleScript.int(d, at: 12) ?? 0, discNumber: AppleScript.int(d, at: 13) ?? 0,
                                   favorited: AppleScript.bool(d, at: 16) ?? false)
            }
        } catch { snap.connected = false }
        return (snap, midMs)
    }

    private func tell(_ body: String, cacheable: Bool = false) throws {
        _ = try `as`.execute("tell application \"Music\"\n\(body)\nend tell", priority: true, cacheable: cacheable)
    }

    func playpause() throws { try tell("playpause", cacheable: true) }
    func next() throws { try tell("next track", cacheable: true) }
    func previous() throws { try tell("previous track", cacheable: true) }
    func play() throws { try tell("play", cacheable: true) }
    func pause() throws { try tell("pause", cacheable: true) }
    func seek(_ s: Double) throws { _ = try `as`.callHandler("seekTo", args: [NSAppleEventDescriptor(double: max(0, s))], inSource: Self.fastHandlersScript) }
    func setMusicSoundVolume(_ v: Int) throws { _ = try `as`.callHandler("setMusicSoundVolume", args: [NSAppleEventDescriptor(int32: Int32(max(0, min(100, v))))], inSource: Self.fastHandlersScript, priority: false) }
    func setVolume(_ v: Int) throws {
        let c = max(0, min(100, v))
        if setSystemVolume(c) { return }
        _ = try `as`.execute("set volume output volume \(c)\(c > 0 ? " without output muted" : "")", label: "as.setVolume")
    }
    func setMute(_ m: Bool) throws {
        if setSystemMute(m) { return }
        _ = try `as`.execute("set volume \(m ? "with" : "without") output muted", label: "as.setMute")
    }
    func setFavorite(_ f: Bool) throws { _ = try `as`.callHandler("setFavCurrent", args: [NSAppleEventDescriptor(boolean: f)], inSource: Self.fastHandlersScript) }
    func setFavorite(trackID: String, inPlaylist pl: String, _ f: Bool) throws {
        let sid = trackID.replacingOccurrences(of: "\"", with: "")
        if pl.isEmpty || pl == "library" { try tell("set favorited of (first track of library playlist 1 whose persistent ID is \"\(sid)\") to \(f)") }
        else { let sp = pl.replacingOccurrences(of: "\"", with: ""); try tell("set favorited of (first track of (first playlist whose persistent ID is \"\(sp)\") whose persistent ID is \"\(sid)\") to \(f)") }
    }
    func setShuffle(_ s: Bool) throws { _ = try `as`.callHandler("setShuffleFlag", args: [NSAppleEventDescriptor(boolean: s)], inSource: Self.fastHandlersScript) }
    func setRepeat(_ r: RepeatMode) throws {
        let m: Int32 = r == .one ? 1 : (r == .all ? 2 : 0)
        _ = try `as`.callHandler("setRepeatMode", args: [NSAppleEventDescriptor(int32: m)], inSource: Self.fastHandlersScript)
    }
    func playPlaylist(id: String, shuffled: Bool) throws {
        let sp = id.replacingOccurrences(of: "\"", with: "")
        let preToggle = shuffled ? "set shuffle enabled to false\ndelay 0.08\nset shuffle enabled to true" : "set shuffle enabled to false"
        try tell("""
            stop
            set pl to first playlist whose persistent ID is "\(sp)"
            \(preToggle)
            try
                set view of front browser window to pl
            end try
            play pl once false
            repeat 12 times
                if player state is playing then exit repeat
                delay 0.1
            end repeat
            set shuffle enabled to \(shuffled)
            """)
    }

    func playTrack(id: String, inPlaylist pl: String, once: Bool = false) throws {
        let sid = id.replacingOccurrences(of: "\"", with: "")
        let onceArg = NSAppleEventDescriptor(boolean: once)
        if pl.isEmpty || pl == "library" {
            _ = try `as`.callHandler("playLibTrack", args: [NSAppleEventDescriptor(string: sid), onceArg], inSource: Self.fastHandlersScript)
        } else {
            let sp = pl.replacingOccurrences(of: "\"", with: "")
            _ = try `as`.callHandler("playPlaylistTrack", args: [NSAppleEventDescriptor(string: sp), NSAppleEventDescriptor(string: sid), onceArg], inSource: Self.fastHandlersScript)
        }
    }

    /// Removes any legacy "Sonoris Queue" playlist left over from earlier versions without touching user playlists.
    func cleanupLegacyQueuePlaylist() {
        guard isRunning() else { return }
        let script = """
        tell application "Music"
            try
                if exists user playlist "Sonoris Queue" then delete user playlist "Sonoris Queue"
            end try
        end tell
        """
        _ = try? `as`.executeBackground(script, cacheable: true, label: "as.cleanupQueue")
    }

    /// Toggles Music.app's native AutoMix checkbox directly inside the Play Queue drawer (background AX, zero Settings popup).
    func setNativeSongTransition(mode: String, seconds: Int) {
        axQueue.sync {
            guard isRunning(), isAccessibilityTrusted(prompt: false) else { return }
            _ = _ensureQueueDrawerOpen()
            guard let w = mainMusicWindow(),
                  let mix = findAX(w, maxDepth: 14, skipTables: true, pred: { self.axStr($0, kAXIdentifierAttribute) == "mixing" }) else { return }
            let curOn = ((ax(mix, kAXValueAttribute) as? NSNumber)?.intValue ?? 0) != 0
            let wantOn = mode != "off"
            if curOn != wantOn {
                _ = AXUIElementPerformAction(mix, kAXPressAction as CFString)
            }
        }
    }

    // MARK: - Single-Source-of-Truth Music.app Continue Playing AX Engine (Background, Non-Activating, Serialized)

    private func axStr(_ el: AXUIElement, _ k: String) -> String { (ax(el, k) as? String) ?? "" }
    private func axActs(_ el: AXUIElement) -> [String] {
        var arr: CFArray?; AXUIElementCopyActionNames(el, &arr); return (arr as? [String]) ?? []
    }
    private func mainMusicWindow() -> AXUIElement? {
        guard isRunning(), isAccessibilityTrusted(prompt: false), let pid = musicPID() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        let wins = (ax(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        if wins.count <= 1 { return wins.first }
        return wins.first(where: {
            self.findAX($0, maxDepth: 12, skipTables: true, pred: { self.axStr($0, kAXIdentifierAttribute) == "headerContainer" }) != nil ||
            self.findAX($0, maxDepth: 14, skipTables: true, pred: { self.axStr($0, kAXIdentifierAttribute) == "Music.miniPlayer.queueButton" }) != nil
        }) ?? wins.first
    }
    private func findAX(_ el: AXUIElement, maxDepth: Int = 16, _ d: Int = 0, skipTables: Bool = false, pred: (AXUIElement) -> Bool) -> AXUIElement? {
        if d > maxDepth { return nil }
        if pred(el) { return el }
        if skipTables {
            let role = axStr(el, kAXRoleAttribute)
            if role == "AXTable" || role == "AXOutline" || role == "AXMenu" { return nil }
        }
        for c in (ax(el, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(80) {
            if let hit = findAX(c, maxDepth: maxDepth, d + 1, skipTables: skipTables, pred: pred) { return hit }
        }
        return nil
    }
    private func findAllAX(_ el: AXUIElement, maxDepth: Int = 16, _ d: Int = 0, pred: (AXUIElement) -> Bool, out: inout [AXUIElement]) {
        if d > maxDepth { return }
        if pred(el) { out.append(el) }
        for c in (ax(el, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(80) {
            findAllAX(c, maxDepth: maxDepth, d + 1, pred: pred, out: &out)
        }
    }

    /// Opens an AppKit NSMenu from a `More` button on a parallel thread and clicks the first matching title while keeping Music.app strictly in the background.
    private func pressMoreMenuItem(moreBtn: AXUIElement, window: AXUIElement, titles: [String], flushAfter: Bool = true) -> Bool {
        beginBackgroundBatch()
        defer { endBackgroundBatch(flushQueueUI: flushAfter) }

        if shouldSuppressForeground() {
            hideMusicAndWait(maxMs: 120)
        }

        AXUIElementSetMessagingTimeout(moreBtn, 0.9)
        let bgDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            _ = AXUIElementPerformAction(moreBtn, kAXPressAction as CFString)
            bgDone.signal()
        }
        var ok = false
        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline {
            usleep(20_000)
            if let menu = findAX(moreBtn, maxDepth: 3, pred: { self.axStr($0, kAXRoleAttribute) == "AXMenu" }) {
                var items: [AXUIElement] = []
                findAllAX(menu, maxDepth: 2, pred: { self.axStr($0, kAXRoleAttribute) == "AXMenuItem" }, out: &items)
                if !items.isEmpty {
                    for want in titles {
                        if let hit = items.first(where: { self.axStr($0, kAXTitleAttribute).caseInsensitiveCompare(want) == .orderedSame }) {
                            ok = AXUIElementPerformAction(hit, kAXPressAction as CFString) == .success
                            break
                        }
                    }
                    if !ok {
                        _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
                    }
                    break
                }
            }
        }
        // Wait for Music.app's modal NSMenu tracking loop to exit cleanly before issuing any subsequent AX/AppleEvent calls.
        _ = bgDone.wait(timeout: .now() + 0.55)
        if !ok {
            dismissAnyMusicMenus(near: moreBtn)
        }
        return ok
    }

    private func pressMoreMenuItem(moreBtn: AXUIElement, window: AXUIElement, title: String) -> Bool {
        pressMoreMenuItem(moreBtn: moreBtn, window: window, titles: [title])
    }

    private func queueContainer(in w: AXUIElement) -> (group: AXUIElement, table: AXUIElement)? {
        guard let qg = findAX(w, maxDepth: 12, skipTables: true, pred: { self.axStr($0, kAXIdentifierAttribute) == "headerContainer" }),
              let tbl = findAX(qg, maxDepth: 8, skipTables: true, pred: { self.axStr($0, kAXRoleAttribute) == "AXTable" }) else { return nil }
        return (qg, tbl)
    }

    @discardableResult
    private func _ensureQueueDrawerOpen() -> Bool {
        guard let w = mainMusicWindow() else { return false }
        if queueContainer(in: w) != nil { return true }
        guard let btn = findAX(w, maxDepth: 14, skipTables: true, pred: { self.axStr($0, kAXIdentifierAttribute) == "Music.miniPlayer.queueButton" }) else { return false }
        guard AXUIElementPerformAction(btn, kAXPressAction as CFString) == .success else { return false }
        for _ in 0..<15 {
            usleep(45_000)
            if queueContainer(in: w) != nil { return true }
        }
        return false
    }

    /// Ensures Music.app's right-side Continue Playing drawer is open in the background (zero focus steal).
    @discardableResult
    func ensureQueueDrawerOpen() -> Bool { axQueue.sync { _ensureQueueDrawerOpen() } }

    /// Single-pass fast parser for a Continue Playing `AXRow` (avoids recursive double-walk over 65+ rows; ~12x faster).
    private func parseQueueRow(_ r: AXUIElement) -> (isData: Bool, title: String, artist: String, header: String, fromLabel: String, actionBtn: AXUIElement?) {
        let rowKids = (ax(r, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        let items: [AXUIElement] = {
            if let first = rowKids.first, axStr(first, kAXRoleAttribute) == "AXCell" {
                return (ax(first, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            }
            return rowKids
        }()
        var txts: [String] = []
        var actBtn: AXUIElement?
        var fromLabel = ""
        func inspect(_ el: AXUIElement, _ depth: Int) {
            let role = axStr(el, kAXRoleAttribute)
            if role == "AXStaticText" || role == "AXTextField" {
                if txts.count < 2 {
                    let v = axStr(el, kAXValueAttribute)
                    let s = (v.isEmpty ? axStr(el, kAXTitleAttribute) : v).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty { txts.append(s) }
                }
                return
            }
            if role == "AXButton" {
                if actBtn == nil && axStr(el, kAXIdentifierAttribute) == "actionButton" {
                    actBtn = el
                    return
                }
                if fromLabel.isEmpty {
                    let t = axStr(el, kAXTitleAttribute)
                    if t.hasPrefix("From ") { fromLabel = String(t.dropFirst(5)).trimmingCharacters(in: .whitespaces) }
                }
                return
            }
            if depth < 2 && (role == "AXGroup" || role == "AXCell") {
                for c in (ax(el, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(8) { inspect(c, depth + 1) }
            }
        }
        for el in items.prefix(10) { inspect(el, 0) }
        if actBtn != nil {
            let title = txts.first ?? ""
            let rawArt = txts.count >= 2 ? txts[1] : ""
            let artist = (rawArt.components(separatedBy: " — ").first?.components(separatedBy: " · ").first ?? rawArt).trimmingCharacters(in: .whitespaces)
            return (true, title, artist, "", "", actBtn)
        }
        return (false, "", "", txts.first ?? "", fromLabel, nil)
    }

    private func sectionHeaderTitle(_ r: AXUIElement) -> String { parseQueueRow(r).header }

    /// Returns ONLY upcoming data rows (inside `Queue` and `Continue Playing` sections), skipping any `History` rows above them.
    private func queueDataRows(in tbl: AXUIElement, limit: Int = 65) -> [AXUIElement] {
        let rows = (ax(tbl, kAXRowsAttribute) as? [AXUIElement]) ?? []
        var out: [AXUIElement] = []
        out.reserveCapacity(min(rows.count, limit))
        var inHistory = false
        for r in rows.prefix(limit + 30) {
            if out.count >= limit { break }
            let p = parseQueueRow(r)
            if !p.isData {
                let hdr = p.header.lowercased()
                if hdr == "history" { inHistory = true }
                else if !hdr.isEmpty { inHistory = false }
                continue
            }
            if !inHistory { out.append(r) }
        }
        return out
    }

    private func rowTexts(_ r: AXUIElement) -> (title: String, artist: String)? {
        let p = parseQueueRow(r)
        guard p.isData, !p.title.isEmpty, !p.artist.isEmpty else { return nil }
        return (p.title, p.artist)
    }

    private func rowSig(_ r: AXUIElement) -> String {
        guard let t = rowTexts(r) else { return "" }
        return "\(t.title.lowercased())|\(t.artist.lowercased())"
    }

    private func topQueueSigs(in tbl: AXUIElement, limit: Int = 4) -> [String] {
        let rows = (ax(tbl, kAXRowsAttribute) as? [AXUIElement]) ?? []
        var out: [String] = []
        out.reserveCapacity(limit)
        var inHistory = false
        for r in rows.prefix(limit + 30) {
            if out.count >= limit { break }
            let p = parseQueueRow(r)
            if !p.isData {
                let hdr = p.header.lowercased()
                if hdr == "history" { inHistory = true }
                else if !hdr.isEmpty { inHistory = false }
                continue
            }
            if !inHistory { out.append("\(p.title.lowercased())|\(p.artist.lowercased())") }
        }
        return out
    }

    @discardableResult
    private func waitForQueueChange(in tbl: AXUIElement, from prev: [String], timeout: TimeInterval = 0.7) -> [String] {
        let lim = max(3, prev.count)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let cur = topQueueSigs(in: tbl, limit: lim)
            if cur != prev { return cur }
            usleep(35_000)
        }
        return topQueueSigs(in: tbl, limit: lim)
    }

    struct NativeQueueSnapshot: Sendable {
        var sourceLabel: String
        var hasManualQueue: Bool
        var rows: [(title: String, artist: String)]
        var autoMixOn: Bool?
    }

    /// Reads Music.app's real live `Continue Playing` queue directly from macOS Accessibility.
    func readContinuePlayingQueue(ensureOpen: Bool = false) -> NativeQueueSnapshot? {
        axQueue.sync {
            guard isRunning(), isAccessibilityTrusted(prompt: false) else { return nil }
            if ensureOpen { _ = _ensureQueueDrawerOpen() }
            guard let w = mainMusicWindow(), let (qg, tbl) = queueContainer(in: w) else { return nil }

            let mixVal: Bool? = findAX(qg, maxDepth: 6, skipTables: true, pred: { self.axStr($0, kAXIdentifierAttribute) == "mixing" })
                .flatMap { (self.ax($0, kAXValueAttribute) as? NSNumber)?.intValue }
                .map { $0 != 0 }

            var sourceLabel = ""
            var hasManualQueue = false
            let rawRows = (ax(tbl, kAXRowsAttribute) as? [AXUIElement]) ?? []
            var parsed: [(String, String)] = []
            parsed.reserveCapacity(min(rawRows.count, 50))
            var inHistory = false

            for r in rawRows.prefix(90) {
                let p = parseQueueRow(r)
                if !p.isData {
                    let hdr = p.header.lowercased()
                    if hdr == "history" { inHistory = true; continue }
                    else if !hdr.isEmpty {
                        inHistory = false
                        if hdr == "queue" { hasManualQueue = true }
                    }
                    if !inHistory && sourceLabel.isEmpty && !p.fromLabel.isEmpty {
                        sourceLabel = p.fromLabel
                    }
                    continue
                }
                if inHistory { continue }
                if parsed.count >= 50 { break }
                if !p.title.isEmpty && !p.artist.isEmpty { parsed.append((p.title, p.artist)) }
            }
            return NativeQueueSnapshot(sourceLabel: sourceLabel, hasManualQueue: hasManualQueue, rows: parsed, autoMixOn: mixVal)
        }
    }

    /// Removes a specific row element from `Queue` or `Continue Playing` using ONLY Music.app's silent AX custom action (never pops an L101 menu).
    @discardableResult
    private func removeRowElement(_ row: AXUIElement, in tbl: AXUIElement, window w: AXUIElement) -> Bool {
        let prev = topQueueSigs(in: tbl)
        if let remAct = axActs(row).first(where: { $0.contains("Remove") }),
           AXUIElementPerformAction(row, remAct as CFString) == .success {
            if waitForQueueChange(in: tbl, from: prev, timeout: 0.55) != prev { return true }
        }
        return false
    }

    /// Clears ONLY the manual `Queue` section (0 ms no-op if no manual queue exists), leaving Continue Playing for `play pl` to replace natively.
    @discardableResult
    func clearManualQueueOnly() -> Bool {
        axQueue.sync {
            guard isRunning(), isAccessibilityTrusted(prompt: false), let w = mainMusicWindow(), let (_, tbl) = queueContainer(in: w) else { return false }
            let rows = (ax(tbl, kAXRowsAttribute) as? [AXUIElement]) ?? []
            for r in rows.prefix(30) {
                let isData = findAX(r, maxDepth: 4, pred: { self.axStr($0, kAXIdentifierAttribute) == "actionButton" }) != nil
                if !isData, sectionHeaderTitle(r).lowercased() == "queue",
                   let btn = findAX(r, maxDepth: 5, pred: { self.axStr($0, kAXRoleAttribute) == "AXButton" && self.axStr($0, kAXTitleAttribute) == "Clear" }) {
                    let prev = topQueueSigs(in: tbl, limit: 4)
                    if AXUIElementPerformAction(btn, kAXPressAction as CFString) == .success {
                        _ = waitForQueueChange(in: tbl, from: prev, timeout: 0.7)
                        return true
                    }
                }
            }
            return false
        }
    }

    /// Presses ALL upcoming `Clear` buttons inside `Queue` and `Continue Playing` (never touching `History`) until empty.
    @discardableResult
    func clearNativeQueue() -> Bool {
        axQueue.sync {
            guard _ensureQueueDrawerOpen(), let w = mainMusicWindow(), let (_, tbl) = queueContainer(in: w) else { return false }
            var pressedAny = false
            for _ in 0..<4 {
                if queueDataRows(in: tbl, limit: 1).isEmpty { break }
                let rows = (ax(tbl, kAXRowsAttribute) as? [AXUIElement]) ?? []
                var clears: [AXUIElement] = []
                var inHistory = false
                for r in rows.prefix(120) {
                    let isData = findAX(r, maxDepth: 4, pred: { self.axStr($0, kAXIdentifierAttribute) == "actionButton" }) != nil
                    if !isData {
                        let hdr = sectionHeaderTitle(r).lowercased()
                        if hdr == "history" { inHistory = true; continue }
                        else if !hdr.isEmpty { inHistory = false }
                        if !inHistory, let btn = findAX(r, maxDepth: 5, pred: { self.axStr($0, kAXRoleAttribute) == "AXButton" && self.axStr($0, kAXTitleAttribute) == "Clear" }) {
                            clears.append(btn)
                        }
                    }
                }
                if clears.isEmpty { break }
                let prev = topQueueSigs(in: tbl, limit: 4)
                for c in clears {
                    if AXUIElementPerformAction(c, kAXPressAction as CFString) == .success { pressedAny = true }
                    usleep(90_000)
                }
                _ = waitForQueueChange(in: tbl, from: prev, timeout: 0.9)
            }
            return pressedAny || queueDataRows(in: tbl, limit: 1).isEmpty
        }
    }

    /// Removes a specific upcoming track (0-indexed in upcoming list) directly from Music.app's Continue Playing queue.
    @discardableResult
    func removeNativeQueueRow(at upcomingIndex: Int) -> Bool {
        axQueue.sync {
            guard upcomingIndex >= 0, _ensureQueueDrawerOpen(), let w = mainMusicWindow(), let (_, tbl) = queueContainer(in: w) else { return false }
            let wasVisible = isMusicLayer0Visible()
            let wasActive = runningMusicApp()?.isActive ?? false
            defer {
                if !wasActive && !wasVisible { hideMusicAndWait(maxMs: 90) }
            }
            let rows = queueDataRows(in: tbl, limit: upcomingIndex + 2)
            guard upcomingIndex < rows.count else { return false }
            let prev = topQueueSigs(in: tbl)
            if let remAct = axActs(rows[upcomingIndex]).first(where: { $0.contains("Remove") }),
               AXUIElementPerformAction(rows[upcomingIndex], remAct as CFString) == .success {
                if !wasActive && !wasVisible, let m = runningMusicApp() {
                    usleep(40_000)
                    _ = m.unhide()
                    usleep(120_000)
                }
                if waitForQueueChange(in: tbl, from: prev, timeout: 0.55) != prev { return true }
            }
            return removeRowElement(rows[upcomingIndex], in: tbl, window: w)
        }
    }

    /// Jumps directly to upcoming row `upcomingIndex` in Music.app's real Continue Playing queue while preserving all subsequent tracks.
    @discardableResult
    func jumpNativeQueueRow(at upcomingIndex: Int) -> Bool {
        axQueue.sync {
            guard upcomingIndex >= 0, _ensureQueueDrawerOpen(), let w = mainMusicWindow(), let (_, tbl) = queueContainer(in: w) else { return false }
            for _ in 0..<upcomingIndex {
                guard let first = queueDataRows(in: tbl, limit: 1).first else { break }
                _ = removeRowElement(first, in: tbl, window: w)
            }
            try? next()
            usleep(120_000)
            try? play()
            return true
        }
    }

    /// Reorders an upcoming track inside Music.app's real Continue Playing queue using native Play Next + dedup (zero mouse hijack, zero focus steal, zero duplicates).
    @discardableResult
    func moveNativeQueueRow(from upcomingFrom: Int, to upcomingTo: Int) -> Bool {
        axQueue.sync {
            guard upcomingFrom >= 0, upcomingTo >= 0, upcomingFrom != upcomingTo,
                  _ensureQueueDrawerOpen(), let w = mainMusicWindow(), let (_, tbl) = queueContainer(in: w) else { return false }
            let wasVisible = isMusicLayer0Visible()
            let wasActive = runningMusicApp()?.isActive ?? false
            defer {
                if !wasActive && !wasVisible { hideMusicAndWait(maxMs: 90) }
            }
            func promoteToTop(_ idx: Int) -> Bool {
                let rows = queueDataRows(in: tbl, limit: max(idx + 3, 20))
                guard idx < rows.count,
                      let moreBtn = findAX(rows[idx], maxDepth: 4, pred: { self.axStr($0, kAXIdentifierAttribute) == "actionButton" }) else { return false }
                let beforeCount = rows.count
                let targetSig = rowSig(rows[idx])
                let prev = topQueueSigs(in: tbl)
                guard pressMoreMenuItem(moreBtn: moreBtn, window: w, titles: ["Play Next"]) else { return false }
                if !wasActive && !isMusicLayer0Visible(), let m = runningMusicApp() {
                    _ = m.unhide()
                    usleep(110_000)
                }
                _ = waitForQueueChange(in: tbl, from: prev, timeout: 1.2)
                // If row lived in Continue Playing, Music.app copies it into Queue — remove original at idx + 1 so total count stays exact!
                let afterRows = queueDataRows(in: tbl, limit: max(idx + 4, 22))
                if afterRows.count > beforeCount && (idx + 1) < afterRows.count && rowSig(afterRows[idx + 1]) == targetSig {
                    _ = removeRowElement(afterRows[idx + 1], in: tbl, window: w)
                }
                return true
            }
            if upcomingTo == 0 { return promoteToTop(upcomingFrom) }
            guard upcomingTo <= 8 else { return promoteToTop(upcomingFrom) }
            guard promoteToTop(upcomingFrom) else { return false }
            for _ in 0..<upcomingTo {
                if !promoteToTop(upcomingTo) { break }
            }
            return true
        }
    }

    /// Inserts a library track natively into Music.app's real queue via reveal + synchronized More -> Play Next / Add to Queue (strictly background).
    @discardableResult
    func insertLibraryTrackIntoNativeQueue(id: String, inPlaylist pl: String, playNext: Bool) -> Bool {
        axQueue.sync {
            guard isRunning(), isAccessibilityTrusted(prompt: false) else { return false }
            bgLock.lock()
            let insideOuterBatch = bgBatchDepth > 0
            bgLock.unlock()

            beginBackgroundBatch()
            _ = _ensureQueueDrawerOpen()
            let sid = id.replacingOccurrences(of: "\"", with: "")
            let revealCmd: String
            if pl.isEmpty || pl == "library" {
                revealCmd = "reveal (first track of library playlist 1 whose persistent ID is \"\(sid)\")"
            } else {
                let sp = pl.replacingOccurrences(of: "\"", with: "")
                revealCmd = "try\nreveal (first track of (first playlist whose persistent ID is \"\(sp)\") whose persistent ID is \"\(sid)\")\non error\nreveal (first track of library playlist 1 whose persistent ID is \"\(sid)\")\nend try"
            }
            let prevQueueSigs: [String]? = insideOuterBatch ? nil : mainMusicWindow().flatMap { queueContainer(in: $0)?.table }.map { topQueueSigs(in: $0) }
            guard (try? tell(revealCmd)) != nil else {
                endBackgroundBatch(flushQueueUI: false)
                return false
            }

            var moreBtn: AXUIElement?
            var win: AXUIElement?
            let deadline = Date().addingTimeInterval(1.2)
            while Date() < deadline {
                usleep(45_000)
                guard let w = mainMusicWindow() else { continue }
                win = w
                if let trkTbl = findAX(w, maxDepth: 16, skipTables: true, pred: { self.axStr($0, kAXIdentifierAttribute) == "trackTable" }) {
                    let row = (ax(trkTbl, kAXSelectedRowsAttribute) as? [AXUIElement])?.first
                        ?? (ax(trkTbl, kAXRowsAttribute) as? [AXUIElement])?.first
                    if let row, let mb = findAX(row, maxDepth: 6, pred: { self.axStr($0, kAXIdentifierAttribute) == "actionButton" }) {
                        moreBtn = mb
                        break
                    }
                }
            }
            guard let moreBtn, let win else {
                endBackgroundBatch(flushQueueUI: false)
                return false
            }
            let titles = playNext ? ["Play Next"] : ["Add to Queue", "Play Last", "Play Next"]
            let ok = pressMoreMenuItem(moreBtn: moreBtn, window: win, titles: titles, flushAfter: !insideOuterBatch)
            // End our batch scope and wait for Continue Playing AX rows to commit BEFORE re-hiding when Music started hidden.
            endBackgroundBatch(flushQueueUI: ok && !insideOuterBatch) {
                if ok, !insideOuterBatch, let prev = prevQueueSigs, let (_, tbl) = self.queueContainer(in: win) {
                    _ = self.waitForQueueChange(in: tbl, from: prev, timeout: 0.8)
                }
            }
            return ok
        }
    }
    func openLocation(_ url: String) throws { try tell("open location \"\(url.replacingOccurrences(of: "\"", with: ""))\"") }
    func playStreamURL(_ url: String) throws { try openLocation(url) }

    func currentTrackLyrics() -> String? {
        guard isRunning() else { return nil }
        let script = """
        tell application "Music"
            try
                return lyrics of current track
            on error
                return ""
            end try
        end tell
        """
        if let s = try? `as`.executeBackground(script, cacheable: true, label: "as.lyrics").stringValue {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        // Fallback: read live/static lyrics directly from Music.app's AX Lyrics panel if open (never activates/flashes)
        return readAXLyrics()
    }

    func readAXLyrics() -> String? {
        guard isRunning(), isAccessibilityTrusted(prompt: false), let pid = musicPID() else { return nil }
        let axApp = AXUIElementCreateApplication(pid)
        var lines: [String] = []
        func findLyricsGroup(_ el: AXUIElement, _ d: Int) -> AXUIElement? {
            if d > 8 { return nil }
            let role = (ax(el, kAXRoleAttribute) as? String) ?? ""
            let desc = (ax(el, kAXDescriptionAttribute) as? String) ?? ""
            if role == "AXGroup" && desc == "Lyrics" { return el }
            for c in (ax(el, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(24) {
                if let hit = findLyricsGroup(c, d + 1) { return hit }
            }
            return nil
        }
        func collectText(_ el: AXUIElement, _ d: Int) {
            if d > 4 { return }
            for attr in [kAXTitleAttribute, kAXValueAttribute] {
                if let t = ax(el, attr) as? String {
                    let s = t.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty && s != "Lyrics" && !s.hasPrefix("Written By:") {
                        lines.append(s)
                        return
                    }
                }
            }
            for c in (ax(el, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(8) { collectText(c, d + 1) }
        }
        for w in (ax(axApp, kAXWindowsAttribute) as? [AXUIElement] ?? []) {
            if let grp = findLyricsGroup(w, 0),
               let sa = (ax(grp, kAXChildrenAttribute) as? [AXUIElement])?.first {
                for child in (ax(sa, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(160) {
                    collectText(child, 0)
                }
            }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    // MARK: - Catalog AX Automation (Background, Non-Activating)

    func performCatalogAction(url rawURL: String, trackName: String, action: CatalogAction) -> Bool {
        axQueue.sync {
            guard isAccessibilityTrusted(prompt: false) else { return false }
            ensureRunning()
            guard let pid = musicPID(),
                  let targetURL = URL(string: rawURL.replacingOccurrences(of: "https://music.apple.com", with: "music://music.apple.com")),
                  let musicAppURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: musicBundleID) else { return false }

            beginBackgroundBatch()
            defer { endBackgroundBatch(flushQueueUI: true) }

            // Open deep-link directly inside Music.app WITHOUT activating or flashing its window to the foreground.
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            cfg.hides = false
            let openSem = DispatchSemaphore(value: 0)
            NSWorkspace.shared.open([targetURL], withApplicationAt: musicAppURL, configuration: cfg) { _, _ in openSem.signal() }
            _ = openSem.wait(timeout: .now() + 0.9)

            let app = AXUIElementCreateApplication(pid)
            let deadline = Date().addingTimeInterval(3.8)
            var moreBtn: AXUIElement?, playBtn: AXUIElement?
            while Date() < deadline {
                for w in (ax(app, kAXWindowsAttribute) as? [AXUIElement] ?? []) {
                    if let row = findRow(w, trackName) {
                        moreBtn = findEl(row, "AXButton", "More"); playBtn = findEl(row, "AXButton", "Play")
                        if moreBtn != nil || playBtn != nil { break }
                    }
                }
                if moreBtn != nil || playBtn != nil { break }
                usleep(45_000)
            }
            // Pure Accessibility IPC press — stays strictly in the background.
            if action == .play, let playBtn {
                if AXUIElementPerformAction(playBtn, kAXPressAction as CFString) == .success { return true }
            }
            guard let moreBtn, let win = (ax(app, kAXWindowsAttribute) as? [AXUIElement])?.first else { return false }
            return pressMoreMenuItem(moreBtn: moreBtn, window: win, title: action.rawValue)
        }
    }

    private func ax(_ el: AXUIElement, _ k: String) -> AnyObject? { var v: AnyObject?; AXUIElementCopyAttributeValue(el, k as CFString, &v); return v }
    private func norm(_ s: String) -> String { s.lowercased().replacingOccurrences(of: #"\s*[\(\[].*?[\)\]]\s*"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines) }
    private func findRow(_ el: AXUIElement, _ target: String, _ d: Int = 0) -> AXUIElement? {
        if d > 10 { return nil }
        if (ax(el, kAXRoleAttribute) as? String) == "AXRow" {
            let lt = target.lowercased().trimmingCharacters(in: .whitespacesAndNewlines), nt = norm(target)
            var hit = false
            func scan(_ x: AXUIElement, _ k: Int) {
                if hit || k > 5 { return }
                if let v = ax(x, kAXValueAttribute) as? String {
                    let lv = v.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                    if lv == lt || (!nt.isEmpty && norm(v) == nt) { hit = true; return }
                }
                for c in (ax(x, kAXChildrenAttribute) as? [AXUIElement] ?? []) { scan(c, k + 1) }
            }
            scan(el, 0); return hit ? el : nil
        }
        for c in (ax(el, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(80) { if let r = findRow(c, target, d + 1) { return r } }
        return nil
    }
    private func findEl(_ el: AXUIElement, _ role: String, _ desc: String, _ d: Int = 0) -> AXUIElement? {
        if d > 6 { return nil }
        if (ax(el, kAXRoleAttribute) as? String) == role, (ax(el, kAXDescriptionAttribute) as? String ?? "").caseInsensitiveCompare(desc) == .orderedSame { return el }
        for c in (ax(el, kAXChildrenAttribute) as? [AXUIElement] ?? []) { if let f = findEl(c, role, desc, d + 1) { return f } }
        return nil
    }

    // MARK: - Deduplicated Library Index & Artwork Cache

    func fetchLibrary() -> (tracks: [String: TrackMeta], library: [String], playlists: [PlaylistMeta], libPID: String)? {
        guard let lib = try? ITLibrary(apiVersion: "1.1") else { return fetchLibraryAS() }
        var tracks: [String: TrackMeta] = [:], libOrder: [String] = [], playlists: [PlaylistMeta] = [], artIdx: [String: Data] = [:]
        var albumArtCache: [String: Data] = [:]
        var libPID = ""
        for item in lib.allMediaItems where item.mediaKind == .kindSong {
            let pid = String(format: "%016llX", item.persistentID.uint64Value)
            let artist = item.artist?.name ?? ""
            if item.title.hasPrefix("mzaf_") && artist.isEmpty { continue }
            let rawStoreID = ((item as NSObject).value(forKey: "storeItemID") as? NSNumber)?.int64Value
                ?? ((item as NSObject).value(forKey: "subscriptionAdamID") as? NSNumber)?.int64Value ?? 0
            let al = item.album.title ?? "", aa = item.album.albumArtist ?? ""
            tracks[pid] = TrackMeta(i: pid, n: item.title, a: artist, al: al,
                                    aa: aa, d: Double(item.totalTime) / 1000.0,
                                    tn: item.trackNumber, dn: item.album.discNumber, y: item.year, g: item.genre,
                                    da: item.addedDate?.timeIntervalSince1970 ?? 0, c: item.album.isCompilation,
                                    fav: false, sid: rawStoreID > 0 ? String(rawStoreID) : "")
            // Deduplicate artwork by album key so we read & hold 1 copy per album (10x less RAM + faster refresh!)
            let albKey = al.isEmpty ? pid : "\(al.lowercased())|\((aa.isEmpty ? artist : aa).lowercased())"
            if let existing = albumArtCache[albKey] {
                artIdx[pid] = existing
            } else if let imgData = item.artwork?.imageData, !imgData.isEmpty {
                albumArtCache[albKey] = imgData
                artIdx[pid] = imgData
            }
        }
        let customArt = playlistIDsWithArtwork()
        for pl in lib.allPlaylists {
            let pid = String(format: "%016llX", pl.persistentID.uint64Value)
            if pl.isMaster || pl.distinguishedKind == .kindMusic {
                if pl.isMaster { libPID = pid }
                if libOrder.isEmpty || pl.isMaster {
                    let order = pl.items.filter { $0.mediaKind == .kindSong }.map { String(format: "%016llX", $0.persistentID.uint64Value) }.filter { tracks[$0] != nil }
                    if pl.isMaster || libOrder.isEmpty { libOrder = order }
                }
                continue
            }
            guard (pl.distinguishedKind == .kindNone || pl.distinguishedKind.rawValue == 52), !pl.items.isEmpty else { continue }
            let clean = pl.name.replacingOccurrences(of: "\u{200D}", with: "").replacingOccurrences(of: "\u{200B}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            if clean == "Sonoris Queue" { continue }
            let tids = pl.items.filter { $0.mediaKind == .kindSong }.map { String(format: "%016llX", $0.persistentID.uint64Value) }.filter { tracks[$0] != nil }
            let isFavPl = pl.distinguishedKind.rawValue == 52 || clean.caseInsensitiveCompare("Favorite Songs") == .orderedSame
            if isFavPl { for id in tids { tracks[id]?.fav = true } }
            if !tids.isEmpty {
                playlists.append(PlaylistMeta(i: pid, n: clean.isEmpty ? "Untitled Playlist" : pl.name, t: tids, s: isFavPl, ca: customArt.contains(pid)))
            }
        }
        if libOrder.isEmpty { libOrder = Array(tracks.keys) }
        guard !tracks.isEmpty else { return nil }
        artIndexLock.lock(); itLibArtByID = artIdx; artIndexLock.unlock()
        return (tracks, libOrder, playlists, libPID)
    }

    private func fetchLibraryAS() -> (tracks: [String: TrackMeta], library: [String], playlists: [PlaylistMeta], libPID: String)? {
        guard isRunning() else { return nil }
        func colsScript(_ ref: String) -> String {
            """
            use framework "Foundation"
            tell application "Music"
                set p to \(ref)
                set rows to {persistent ID of tracks of p, name of tracks of p, artist of tracks of p, album of tracks of p, album artist of tracks of p, duration of tracks of p, track number of tracks of p, disc number of tracks of p, year of tracks of p, genre of tracks of p}
            end tell
            set dat to current application's NSJSONSerialization's dataWithJSONObject:rows options:0 |error|:(missing value)
            return (current application's NSString's alloc()'s initWithData:dat encoding:(current application's NSUTF8StringEncoding)) as text
            """
        }
        func parse(_ json: String) -> [TrackMeta] {
            guard let data = json.data(using: .utf8), let c = try? JSONSerialization.jsonObject(with: data) as? [[Any]], c.count == 10 else { return [] }
            return c[0].indices.compactMap { i in
                let id = c[0][i] as? String ?? ""; let n = c[1][i] as? String ?? ""; let a = c[2][i] as? String ?? ""
                if id.isEmpty || (n.hasPrefix("mzaf_") && a.isEmpty) { return nil }
                return TrackMeta(i: id, n: n, a: a, al: c[3][i] as? String ?? "", aa: c[4][i] as? String ?? "",
                                 d: (c[5][i] as? NSNumber)?.doubleValue ?? 0, tn: (c[6][i] as? NSNumber)?.intValue ?? 0,
                                 dn: (c[7][i] as? NSNumber)?.intValue ?? 0, y: (c[8][i] as? NSNumber)?.intValue ?? 0,
                                 g: c[9][i] as? String ?? "", da: 0)
            }
        }
        let libPID = (try? `as`.executeBackground("tell application \"Music\" to return persistent ID of library playlist 1", cacheable: true).stringValue) ?? ""
        guard let d = try? `as`.executeBackground(colsScript("library playlist 1"), label: "as.lib") else { return nil }
        var tracks: [String: TrackMeta] = [:], order: [String] = []
        for t in parse(d.stringValue ?? "") { tracks[t.i] = t; order.append(t.i) }
        return tracks.isEmpty ? nil : (tracks, order, [], libPID)
    }

    func itLibraryArtwork(trackID: String) -> Data? {
        artIndexLock.lock(); defer { artIndexLock.unlock() }
        return itLibArtByID[trackID]
    }

    // MARK: - Artwork (AppleScript fallback + Custom Playlist Covers)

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
        guard let d = try? `as`.executeBackground(script, label: "as.art"),
              let data = d.atIndex(1)?.data, !data.isEmpty else { return nil }
        let fmt: ArtFormat = (data.count > 2 && data[0] == 0xFF && data[1] == 0xD8) ? .jpeg : ((data.count > 2 && data[0] == 0x89) ? .png : .unknown)
        return (data, fmt)
    }

    func artwork(forTrackID pid: String, inPlaylist pl: String) -> (Data, ArtFormat)? {
        let sid = pid.replacingOccurrences(of: "\"", with: "")
        if pl.isEmpty || pl == "library" { return artworkData(trackRef: "first track of library playlist 1 whose persistent ID is \"\(sid)\"") }
        let sp = pl.replacingOccurrences(of: "\"", with: "")
        return artworkData(trackRef: "first track of (first playlist whose persistent ID is \"\(sp)\") whose persistent ID is \"\(sid)\"")
    }

    func playlistArtwork(forPlaylistID pid: String) -> (Data, ArtFormat)? {
        artworkData(trackRef: "(first playlist whose persistent ID is \"\(pid.replacingOccurrences(of: "\"", with: ""))\")")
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
        guard let d = try? `as`.executeBackground(script, cacheable: true, label: "as.plArtIDs") else { return [] }
        var ids = Set<String>()
        if d.numberOfItems > 0 { for i in 1...d.numberOfItems { if let s = d.atIndex(i)?.stringValue, !s.isEmpty { ids.insert(s) } } }
        return ids
    }

    // MARK: - AirPlay & System Output Routing

    func airPlayDevices() -> [AirPlayDeviceInfo] {
        let sysDevices = coreAudioOutputDevices()
        var apList: [AirPlayDeviceInfo] = []
        if isRunning() {
            let script = """
            use framework "Foundation"
            tell application "Music"
                try
                    set nms to name of every AirPlay device
                    set kds to kind of every AirPlay device
                    set sels to selected of every AirPlay device
                    set avs to available of every AirPlay device
                    set rows to {}
                    repeat with i from 1 to count of nms
                        set end of rows to {(item i of nms) as text, (item i of kds) as text, item i of sels, item i of avs, 100}
                    end repeat
                on error
                    set rows to {}
                end try
            end tell
            set dat to current application's NSJSONSerialization's dataWithJSONObject:rows options:0 |error|:(missing value)
            return (current application's NSString's alloc()'s initWithData:dat encoding:(current application's NSUTF8StringEncoding)) as text
            """
            if let d = try? `as`.executeBackground(script, cacheable: true, label: "as.airplay"),
               let data = d.stringValue?.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[Any]] {
                apList = arr.compactMap { r in
                    guard r.count >= 5, let nm = r[0] as? String, !nm.isEmpty else { return nil }
                    return AirPlayDeviceInfo(name: nm, kind: r[1] as? String ?? "speaker",
                                             selected: (r[2] as? NSNumber)?.boolValue ?? false,
                                             available: (r[3] as? NSNumber)?.boolValue ?? true,
                                             volume: (r[4] as? NSNumber)?.intValue ?? 100, source: "airplay")
                }
            }
        }
        func normDevName(_ s: String) -> String {
            s.trimmingCharacters(in: .whitespacesAndNewlines)
             .replacingOccurrences(of: "\u{2019}", with: "'")
             .replacingOccurrences(of: "\u{2018}", with: "'")
             .lowercased()
        }
        let extAP = apList.contains { $0.selected && $0.kind.lowercased() != "computer" }
        var out = sysDevices.map { AirPlayDeviceInfo(name: $0.name, kind: $0.kind, selected: !extAP && $0.isDefault, available: true, volume: 100, source: "system") }
        var sysIdx: [String: Int] = [:]
        for (i, d) in out.enumerated() { sysIdx[normDevName(d.name)] = i }
        for ap in apList {
            if !sysDevices.isEmpty && ap.kind.lowercased() == "computer" { continue }
            let key = normDevName(ap.name)
            if let existing = sysIdx[key] {
                if extAP && ap.selected { out[existing].selected = true }
                continue
            }
            out.append(ap)
        }
        return out
    }

    func setAirPlayDevice(name: String, selected: Bool, exclusive: Bool = false) throws {
        if let sys = coreAudioOutputDevices().first(where: { $0.name == name }) {
            var dev = sys.id
            var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            _ = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &dev)
            if isRunning() { try? tell("try\nset current AirPlay devices to {first AirPlay device whose kind is computer}\nend try") }
            return
        }
        let safe = name.replacingOccurrences(of: "\"", with: "")
        if exclusive { try tell("set current AirPlay devices to {first AirPlay device whose name is \"\(safe)\"}") }
        else { try tell("set selected of (first AirPlay device whose name is \"\(safe)\") to \(selected)") }
    }

    func setAirPlayVolume(name: String, volume: Int) throws {
        try tell("set sound volume of (first AirPlay device whose name is \"\(name.replacingOccurrences(of: "\"", with: ""))\") to \(max(0, min(100, volume)))")
    }

    // MARK: - Equalizer

    func readEQ() -> (enabled: Bool, preamp: Double, bands: [Double])? {
        guard isRunning() else { return nil }
        let script = """
        tell application "Music"
            set m to EQ preset "Manual"
            return {EQ enabled, preamp of m, band 1 of m, band 2 of m, band 3 of m, band 4 of m, band 5 of m, band 6 of m, band 7 of m, band 8 of m, band 9 of m, band 10 of m}
        end tell
        """
        guard let d = try? `as`.executeBackground(script, cacheable: true, label: "as.readEQ") else { return nil }
        return (AppleScript.bool(d, at: 1) ?? false, AppleScript.double(d, at: 2) ?? 0, (3...12).map { AppleScript.double(d, at: $0) ?? 0 })
    }

    func setEQEnabled(_ on: Bool, ensureManual: Bool = false) throws {
        let body = ensureManual ? "set current EQ preset to EQ preset \"Manual\"\nset EQ enabled to \(on)" : "set EQ enabled to \(on)"
        if (try? tell(body)) != nil { return }
        guard isAccessibilityTrusted(prompt: false) else { throw ASErr.exec("Accessibility required for EQ") }
        beginBackgroundBatch()
        defer { endBackgroundBatch(flushQueueUI: false) }
        if shouldSuppressForeground() { hideMusicAndWait(maxMs: 100) }
        let sel = ensureManual ? "set pu to pop up button 1 of ew\ntry\nif (value of attribute \"AXValue\" of pu) is not \"Manual\" then\nclick pu\ndelay 0.25\nclick menu item \"Manual\" of menu 1 of pu\ndelay 0.12\nend if\nend try\n" : ""
        _ = try `as`.execute("""
        tell application "System Events" to tell process "Music"
            set opened to false
            if not (exists window "Equalizer") then
                click menu item "Equalizer" of menu 1 of menu bar item "Window" of menu bar 1
                delay 0.45
                set opened to true
            end if
            try
                set ew to window "Equalizer"
                \(sel)set cb to checkbox 1 of ew
                if ((value of cb) as boolean) is not \(on) then click cb
            end try
            if opened then
                try
                    close window "Equalizer"
                end try
            end if
        end tell
        """, label: "as.eqToggleAX")
    }

    func setEQBand(index: Int, value: Double) throws {
        let v = max(-12, min(12, value))
        try tell(index == 0 ? "set preamp of EQ preset \"Manual\" to \(v)" : "set band \(index) of EQ preset \"Manual\" to \(v)")
    }

    func writeManual(preamp: Double, bands: [Double]) throws {
        guard bands.count == 10 else { return }
        let lines = bands.enumerated().map { "set band \($0.offset + 1) of m to \(max(-12, min(12, $0.element)))" }.joined(separator: "\n")
        try tell("set m to EQ preset \"Manual\"\nset preamp of m to \(max(-12, min(12, preamp)))\n\(lines)")
    }
}
