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
    case play = "Play", playNext = "Play Next", addToLibrary = "Add to Library"
}

final class MusicController: @unchecked Sendable {
    static let shared = MusicController()
    private let `as` = AppleScript.shared
    private let musicBundleID = "com.apple.Music"
    private let artIndexLock = NSLock()
    private var itLibArtByID: [String: Data] = [:]

    func isRunning() -> Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: musicBundleID).isEmpty }
    func musicPID() -> pid_t? { NSRunningApplication.runningApplications(withBundleIdentifier: musicBundleID).first?.processIdentifier }
    func ensureRunning() { if !isRunning() { _ = try? `as`.execute("tell application \"Music\" to launch", label: "as.launch") } }
    func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary)
    }
    func probeAutomation() -> Bool {
        guard isRunning() else { return false }
        return (try? `as`.executeBackground("tell application \"Music\" to get name", cacheable: true, label: "as.probe")) != nil
    }

    private static let fastHandlersScript = """
    on playLibTrack(tid)
        tell application "Music" to play (first track of library playlist 1 whose persistent ID is tid) once false
    end playLibTrack
    on playPlaylistTrack(pid, tid)
        tell application "Music"
            try
                set pl to (first playlist whose persistent ID is pid)
                set t to (first track of pl whose persistent ID is tid)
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
                play t once false
            on error
                play (first track of library playlist 1 whose persistent ID is tid) once false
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

    /// Ultra-lightweight steady-state poll (~10 ms): only fetches state, position, and track ID.
    func fastPoll() -> (connected: Bool, state: PlayState, position: Double, trackID: String, volume: Int, muted: Bool) {
        let sv = systemVolume()
        guard isRunning() else { return (false, .stopped, 0, "", sv?.volume ?? 0, sv?.muted ?? false) }
        do {
            let d = try `as`.executeBackground(Self.fastPollScript, cacheable: true, label: "as.fastPoll")
            if d.stringValue == "stopped" { return (true, .stopped, 0, "", sv?.volume ?? 0, sv?.muted ?? false) }
            let st: PlayState
            switch AppleScript.osTypeString(AppleScript.code(d, at: 1) ?? 0) {
            case "kPSP": st = .playing
            case "kPSp": st = .paused
            case "kPSF": st = .fastForwarding
            case "kPSR": st = .rewinding
            default: st = .stopped
            }
            return (true, st, AppleScript.double(d, at: 2) ?? 0, AppleScript.string(d, at: 3) ?? "", sv?.volume ?? 0, sv?.muted ?? false)
        } catch {
            return (false, .stopped, 0, "", sv?.volume ?? 0, sv?.muted ?? false)
        }
    }

    func poll() -> PlayerSnapshot {
        let sv = systemVolume()
        guard isRunning() else {
            return PlayerSnapshot(connected: false, state: .stopped, position: 0, volume: sv?.volume ?? 0, mute: sv?.muted ?? false, shuffle: false, repeat: .off, track: nil, eqEnabled: false)
        }
        var snap = PlayerSnapshot(connected: true, state: .stopped, position: 0, volume: sv?.volume ?? 0, mute: sv?.muted ?? false, shuffle: false, repeat: .off, track: nil, eqEnabled: false)
        do {
            let d = try `as`.executeBackground(Self.pollScript, cacheable: true, label: "as.poll")
            if d.stringValue == "stopped" { return snap }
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
        return snap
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
        try tell("""
            set pl to first playlist whose persistent ID is "\(sp)"
            set shuffle enabled to \(shuffled)
            try
                set view of front browser window to pl
            end try
            play pl once false
            """)
    }

    func playTrack(id: String, inPlaylist pl: String) throws {
        let sid = id.replacingOccurrences(of: "\"", with: "")
        if pl.isEmpty || pl == "library" {
            _ = try `as`.callHandler("playLibTrack", args: [NSAppleEventDescriptor(string: sid)], inSource: Self.fastHandlersScript)
        } else {
            let sp = pl.replacingOccurrences(of: "\"", with: "")
            _ = try `as`.callHandler("playPlaylistTrack", args: [NSAppleEventDescriptor(string: sp), NSAppleEventDescriptor(string: sid)], inSource: Self.fastHandlersScript)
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

    /// Reads the currently playing Music.app playlist so Sonoris mirrors queues started directly on the Mac.
    func readActivePlaylistQueue() -> (label: String, playlistID: String, trackIDs: [String])? {
        guard isRunning() else { return nil }
        let script = """
        use framework "Foundation"
        tell application "Music"
            try
                set cp to current playlist
                set pn to name of cp
                set pid to persistent ID of cp
                if pn is "Library" or pn is "Music" then
                    set pid to "library"
                    set pn to "Library"
                end if
                set tids to persistent ID of tracks of cp
                set dat to current application's NSJSONSerialization's dataWithJSONObject:{pn, pid, tids} options:0 |error|:(missing value)
                return (current application's NSString's alloc()'s initWithData:dat encoding:(current application's NSUTF8StringEncoding)) as text
            on error
                return ""
            end try
        end tell
        """
        guard let d = try? `as`.executeBackground(script, cacheable: true, label: "as.readActiveQueue"),
              let raw = d.stringValue, !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
              arr.count == 3,
              let name = arr[0] as? String,
              let pid = arr[1] as? String,
              let tids = arr[2] as? [String], !tids.isEmpty else { return nil }
        return (name, pid, tids)
    }

    /// Toggles macOS Music.app's real native Song Transitions (AutoMix / Crossfade / Off) when Accessibility is granted.
    func setNativeSongTransition(mode: String, seconds: Int) {
        guard isRunning(), isAccessibilityTrusted(prompt: false) else { return }
        let targetRadio = mode == "automix" ? "AutoMix" : "Crossfade"
        let wantOn = mode != "off"
        let script = """
        tell application "System Events" to tell process "Music"
            try
                set opened to false
                if not (exists window "General") and not (exists window "Playback") then
                    keystroke "," using command down
                    delay 0.35
                    set opened to true
                end if
                set sw to first window whose name is in {"General", "Playback", "Restrictions", "Files", "Advanced"}
                try
                    click button "Playback" of toolbar 1 of sw
                    delay 0.18
                end try
                repeat with cb in checkboxes of sw
                    try
                        if (name of cb) contains "Transition" or (name of cb) contains "Crossfade" then
                            if ((value of cb) as boolean) is not \(wantOn) then click cb
                            exit repeat
                        end if
                    end try
                end repeat
                if \(wantOn) then
                    repeat with rb in radio buttons of radio groups of sw
                        try
                            if (name of rb) contains "\(targetRadio)" then
                                click rb
                                exit repeat
                            end if
                        end try
                    end repeat
                end if
                if opened then click (first button of sw whose subrole is "AXCloseButton")
            end try
        end tell
        """
        _ = try? `as`.executeBackground(script, label: "as.nativeTransition")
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

    /// Reads Music.app's real live `Continue Playing` queue rows via Accessibility when the queue drawer is open.
    /// Returns ordered `(title, subtitle)` pairs directly from macOS Music.app (100% identical to Mac, including shuffle & AutoPlay).
    func readNativeContinuePlayingQueue() -> [(title: String, artist: String)]? {
        guard isRunning(), isAccessibilityTrusted(prompt: false), let pid = musicPID() else { return nil }
        let axApp = AXUIElementCreateApplication(pid)
        func findQueueContainer(_ el: AXUIElement, _ d: Int) -> AXUIElement? {
            if d > 10 { return nil }
            let role = (ax(el, kAXRoleAttribute) as? String) ?? ""
            let id = (ax(el, kAXIdentifierAttribute) as? String) ?? ""
            let desc = (ax(el, kAXDescriptionAttribute) as? String) ?? ""
            let title = (ax(el, kAXTitleAttribute) as? String) ?? ""
            if id == "outline" || id == "trackTable" { return nil }
            let isQueueNamed = desc.localizedCaseInsensitiveContains("Continue Playing")
                || desc.localizedCaseInsensitiveContains("Playing Next")
                || title.localizedCaseInsensitiveContains("Continue Playing")
                || id.localizedCaseInsensitiveContains("queue")
            if isQueueNamed {
                if role == "AXTable" || role == "AXOutline" || role == "AXList" { return el }
                if role == "AXScrollArea" {
                    for c in (ax(el, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(8) {
                        let r = (ax(c, kAXRoleAttribute) as? String) ?? ""
                        if r == "AXTable" || r == "AXOutline" || r == "AXList" { return c }
                    }
                    return el
                }
            }
            for c in (ax(el, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(28) {
                if let hit = findQueueContainer(c, d + 1) { return hit }
            }
            return nil
        }
        func extractTexts(_ el: AXUIElement, _ d: Int, _ out: inout [String]) {
            if d > 6 || out.count >= 3 { return }
            let role = (ax(el, kAXRoleAttribute) as? String) ?? ""
            if role == "AXStaticText" || role == "AXTextField" {
                if let v = (ax(el, kAXValueAttribute) as? String) ?? (ax(el, kAXTitleAttribute) as? String) {
                    let s = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty && s != "Clear" && s != "Continue Playing" && !s.hasPrefix("From ") { out.append(s) }
                }
                return
            }
            for c in (ax(el, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(12) { extractTexts(c, d + 1, &out) }
        }
        for w in (ax(axApp, kAXWindowsAttribute) as? [AXUIElement] ?? []) {
            guard let cont = findQueueContainer(w, 0) else { continue }
            var rawKids = (ax(cont, kAXRowsAttribute) as? [AXUIElement]) ?? (ax(cont, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            if rawKids.count == 1, let only = rawKids.first {
                let r = (ax(only, kAXRoleAttribute) as? String) ?? ""
                if r == "AXTable" || r == "AXOutline" || r == "AXList" || r == "AXGroup" {
                    rawKids = (ax(only, kAXRowsAttribute) as? [AXUIElement]) ?? (ax(only, kAXChildrenAttribute) as? [AXUIElement]) ?? rawKids
                }
            }
            var rows: [(String, String)] = []
            for child in rawKids.prefix(80) {
                var txts: [String] = []
                extractTexts(child, 0, &txts)
                if let t = txts.first, !t.isEmpty {
                    let sub = txts.count > 1 ? txts[1] : ""
                    let artist = sub.components(separatedBy: " — ").first?.components(separatedBy: " · ").first ?? sub
                    rows.append((t, artist.trimmingCharacters(in: .whitespaces)))
                }
            }
            if !rows.isEmpty { return rows }
        }
        return nil
    }

    // MARK: - Catalog AX Automation (Background, Non-Activating)

    func performCatalogAction(url rawURL: String, trackName: String, action: CatalogAction) -> Bool {
        guard isAccessibilityTrusted(prompt: false) else { return false }
        ensureRunning()
        guard let pid = musicPID(),
              let targetURL = URL(string: rawURL.replacingOccurrences(of: "https://music.apple.com", with: "music://music.apple.com")),
              let musicAppURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: musicBundleID) else { return false }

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
        // Pure Accessibility IPC press — never steals focus or hijacks the mouse cursor.
        if action == .play, let playBtn {
            if AXUIElementPerformAction(playBtn, kAXPressAction as CFString) == .success { return true }
        }
        guard let moreBtn else { return false }
        if AXUIElementPerformAction(moreBtn, kAXPressAction as CFString) != .success { return false }
        usleep(110_000)
        for _ in 0..<8 {
            let item = findMenu(moreBtn, action.rawValue)
                ?? (ax(app, kAXWindowsAttribute) as? [AXUIElement] ?? []).lazy.compactMap { self.findMenu($0, action.rawValue) }.first
            if let item, AXUIElementPerformAction(item, kAXPressAction as CFString) == .success { return true }
            usleep(60_000)
        }
        return false
    }

    private func ax(_ el: AXUIElement, _ k: String) -> AnyObject? { var v: AnyObject?; AXUIElementCopyAttributeValue(el, k as CFString, &v); return v }
    private func axCenter(_ el: AXUIElement) -> CGPoint? {
        guard let pv = ax(el, kAXPositionAttribute), let sv = ax(el, kAXSizeAttribute) else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &p); AXValueGetValue(sv as! AXValue, .cgSize, &s)
        return s.width > 0 && s.height > 0 ? CGPoint(x: p.x + s.width / 2, y: p.y + s.height / 2) : nil
    }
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
    private func findMenu(_ el: AXUIElement, _ title: String, _ d: Int = 0) -> AXUIElement? {
        if d > 5 { return nil }
        if (ax(el, kAXRoleAttribute) as? String) == "AXMenuItem", (ax(el, kAXTitleAttribute) as? String ?? "").caseInsensitiveCompare(title) == .orderedSame { return el }
        for c in (ax(el, kAXChildrenAttribute) as? [AXUIElement] ?? []) { if let f = findMenu(c, title, d + 1) { return f } }
        return nil
    }
    private func click(_ pt: CGPoint) {
        let src = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(40_000)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    // MARK: - Deduplicated Library Index & Artwork Cache

    func fetchLibrary() -> (tracks: [String: TrackMeta], library: [String], playlists: [PlaylistMeta], libPID: String)? {
        guard let lib = try? ITLibrary(apiVersion: "1.1") else { return fetchLibraryAS() }
        var tracks: [String: TrackMeta] = [:], libOrder: [String] = [], playlists: [PlaylistMeta] = [], artIdx: [String: Data] = [:]
        var libPID = ""
        for item in lib.allMediaItems where item.mediaKind == .kindSong {
            let pid = String(format: "%016llX", item.persistentID.uint64Value)
            let artist = item.artist?.name ?? ""
            if item.title.hasPrefix("mzaf_") && artist.isEmpty { continue }
            tracks[pid] = TrackMeta(i: pid, n: item.title, a: artist, al: item.album.title ?? "",
                                    aa: item.album.albumArtist ?? "", d: Double(item.totalTime) / 1000.0,
                                    tn: item.trackNumber, dn: item.album.discNumber, y: item.year, g: item.genre,
                                    da: item.addedDate?.timeIntervalSince1970 ?? 0, c: item.album.isCompilation)
            if let imgData = item.artwork?.imageData, !imgData.isEmpty { artIdx[pid] = imgData }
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
        let sel = ensureManual ? "set pu to pop up button 1 of ew\ntry\nif (value of attribute \"AXValue\" of pu) is not \"Manual\" then\nclick pu\ndelay 0.25\nclick menu item \"Manual\" of menu 1 of pu\ndelay 0.12\nend if\nend try\n" : ""
        _ = try `as`.execute("""
        tell application "System Events" to tell process "Music"
            set opened to false
            if not (exists window "Equalizer") then
                click menu item "Equalizer" of menu 1 of menu bar item "Window" of menu bar 1
                delay 0.45
                set opened to true
            end if
            set ew to window "Equalizer"
            \(sel)set cb to checkbox 1 of ew
            if ((value of cb) as boolean) is not \(on) then click cb
            if opened then close ew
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
