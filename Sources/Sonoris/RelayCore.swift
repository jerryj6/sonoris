import Foundation
import AppKit
import FlyingFox
import SonorisCore

// MARK: - Client hub

actor ClientHub {
    private var clients: [UUID: (deviceID: String?, cont: AsyncStream<WSMessage>.Continuation)] = [:]

    func add(_ id: UUID, deviceID: String?, _ cont: AsyncStream<WSMessage>.Continuation) {
        clients[id] = (deviceID, cont)
    }

    func remove(_ id: UUID) -> String? {
        clients.removeValue(forKey: id)?.deviceID
    }

    var count: Int { clients.count }

    var activeDeviceIDs: Set<String> {
        Set(clients.values.compactMap(\.deviceID))
    }

    func broadcast(_ msg: WSMessage) {
        for (_, entry) in clients {
            entry.cont.yield(msg)
        }
    }

    func disconnectDevice(_ deviceID: String) {
        for (id, entry) in clients where entry.deviceID == deviceID {
            entry.cont.finish()
            clients.removeValue(forKey: id)
        }
    }
}

// MARK: - Models

struct PlayQueue: Codable, Sendable {
    var label: String
    var ids: [String]       // "pl|trackID" or "cat|catalogTrackID"
    var index: Int
    var active: Bool
}

struct NetworkEndpoint: Identifiable, Codable, Sendable, Equatable {
    var id: String { kind }
    var kind: String        // "wifi" | "bonjour" | "tailscale" | "localhost"
    var label: String
    var detail: String
    var host: String
    var url: String
}

struct DeviceRecord: Identifiable, Codable, Sendable, Equatable {
    var id: String
    var name: String
    var platform: String
    var browser: String
    var pwa: Bool
    var ip: String
    var transport: String
    var firstSeen: Double
    var lastSeen: Double
    var online: Bool
    var revoked: Bool
}

private struct LibraryPayload: Codable {
    var tracks: [String: TrackMeta]
    var library: [String]
    var playlists: [PlaylistMeta]
}

// MARK: - Core

@MainActor
final class RelayCore: NSObject, ObservableObject, NetServiceDelegate {
    static let shared = RelayCore()

    nonisolated let music = MusicController.shared
    nonisolated let hub = ClientHub()
    nonisolated let server = RelayServer()

    // Published UI / API state
    @Published var snapshot = PlayerSnapshot(connected: false, state: .stopped, position: 0,
                                             volume: 0, mute: false, shuffle: false,
                                             repeat: .off, track: nil, eqEnabled: false)
    @Published var queue: PlayQueue?
    @Published var eq = EQState(enabled: false, preamp: 0,
                                bands: [Double](repeating: 0, count: 10),
                                preset: "harman-warmth",
                                profileName: "Harman Balanced",
                                autoEQ: true,
                                autoReason: "Ready")
    @Published var clientCount = 0
    @Published var automationDenied = false
    @Published var accessibilityOK = false
    @Published var libraryCount = 0
    @Published var musicRunning = false
    @Published var currentArtwork: NSImage?

    // Networking & Pairing
    @Published var endpoints: [NetworkEndpoint] = []
    @Published var selectedKind: String = UserDefaults.standard.string(forKey: "sonorisEndpointKind") ?? "auto" {
        didSet {
            UserDefaults.standard.set(selectedKind, forKey: "sonorisEndpointKind")
            updateActiveURL()
        }
    }
    @Published var activeURL: String = ""
    @Published var pairingCode: String = ""
    @Published var devices: [DeviceRecord] = []
    private var revokedDeviceIDs: Set<String> = []

    var accessKey: String {
        if let k = UserDefaults.standard.string(forKey: "sonorisKey"), !k.isEmpty { return k }
        // Migrate existing paired key from MusicRelay if present
        if let legacy = UserDefaults(suiteName: "com.jerryyong.musicrelay")?.string(forKey: "relayKey"), !legacy.isEmpty {
            UserDefaults.standard.set(legacy, forKey: "sonorisKey")
            return legacy
        }
        let k = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(k, forKey: "sonorisKey")
        return k
    }

    // Library & Queue caches
    private(set) var tracks: [String: TrackMeta] = [:]
    private(set) var libraryOrder: [String] = []
    private(set) var playlists: [PlaylistMeta] = []
    private var cachedLibraryJSON: String = "{\"tracks\":{},\"library\":[],\"playlists\":[]}"
    private(set) var catalogQueueMeta: [String: CatalogMeta] = [:]
    private var lastLibraryFetch = Date.distantPast

    private var pollTask: Task<Void, Never>?
    private var bonjourService: NetService?
    private var lastArtworkID = ""
    private var lastAutoEQTrackID = ""
    private var eqManualOverrideTrackID = ""
    private var itunesGenreCache: [String: String] = [:]

    private var mismatched = 0
    private var lastHandoff = Date.distantPast
    private var seekGraceUntil = Date.distantPast
    private var volumeGraceUntil = Date.distantPast
    private var stateGraceUntil = Date.distantPast
    private var trackGraceUntil = Date.distantPast
    private var optimisticPosition: Double = 0
    private var optimisticVolume: Int = 50
    private var optimisticState: PlayState = .stopped
    private var optimisticTrack: Track? = nil
    private var distObserver: NSObjectProtocol?
    private var lastPushWake = Date.distantPast
    private var fadeActiveTrackID = ""
    private var fadeResetTask: Task<Void, Never>?

    var autoMixMode: String {
        get { UserDefaults.standard.string(forKey: "sonorisAutoMixMode") ?? "off" }
        set { UserDefaults.standard.set(newValue, forKey: "sonorisAutoMixMode") }
    }
    var crossfadeSec: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: "sonorisCrossfadeSec")
            return v >= 2 && v <= 12 ? v : 6
        }
        set { UserDefaults.standard.set(max(2, min(12, newValue)), forKey: "sonorisCrossfadeSec") }
    }
    private var lastBroadcastTrackID = ""
    private var lastBroadcastState: PlayState = .stopped
    private var handoffKey = ""
    private var handoffTries = 0
    private var lastConfirmedPlayKey = ""
    private var tickNo = 0
    private var lastNetRefresh = Date.distantPast

    private var eqAutoEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: "sonorisAutoEQ") == nil { return true }
            return UserDefaults.standard.bool(forKey: "sonorisAutoEQ")
        }
        set { UserDefaults.standard.set(newValue, forKey: "sonorisAutoEQ") }
    }

    private var eqFallbackID: String {
        get { UserDefaults.standard.string(forKey: "sonorisEQFallback") ?? "harman-warmth" }
        set { UserDefaults.standard.set(newValue, forKey: "sonorisEQFallback") }
    }

    private var eqActiveProfileID: String {
        get { UserDefaults.standard.string(forKey: "sonorisEQProfile") ?? "harman-warmth" }
        set { UserDefaults.standard.set(newValue, forKey: "sonorisEQProfile") }
    }

    private var eqEnabledKnown = false
    private var eqWindowModeIsManual = false
    private var eqPrimed = false
    private var activePreviewTrack: CatalogMeta? = nil

    var isDemoMode: Bool {
        CommandLine.arguments.contains("--demo") || ProcessInfo.processInfo.environment["SONORIS_DEMO"] == "1"
    }

    func start() {
        loadDevices()
        rotatePairingCode()
        refreshNetworkEndpoints()
        startBonjour()

        if isDemoMode {
            loadDemoLibrary()
            Task { await server.start(core: self) }
            return
        }

        distObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.Music.playerInfo"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let now = Date()
                if now.timeIntervalSince(self.lastPushWake) < 0.08 { return }
                self.lastPushWake = now
                _ = await self.tick()
            }
        }

        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                let delay = await self?.tick() ?? 1.2
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
        Task { await server.start(core: self) }
        Task { [weak self] in
            await self?.refreshEQ()
            await self?.refreshLibrary(force: true)
        }
    }

    func rotatePairingCode() {
        pairingCode = String(format: "%06d", Int.random(in: 100_000...999_999))
    }

    func rotateAccessKey() {
        let k = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(k, forKey: "sonorisKey")
        refreshNetworkEndpoints()
    }

    // MARK: - Networking & Bonjour

    private func startBonjour() {
        let host = Host.current().localizedName ?? "Mac"
        let svc = NetService(domain: "local.", type: "_sonoris._tcp.", name: "Sonoris on \(host)", port: 7777)
        svc.delegate = self
        svc.publish()
        bonjourService = svc
    }

    func refreshNetworkEndpoints() {
        let key = accessKey
        let discovered = Self.discoverEndpoints(key: key)
        endpoints = discovered
        updateActiveURL()
    }

    private func applyEndpoints(_ eps: [NetworkEndpoint]) {
        if eps != endpoints {
            endpoints = eps
            updateActiveURL()
        }
    }

    private func updateActiveURL() {
        if selectedKind != "auto", let match = endpoints.first(where: { $0.kind == selectedKind }) {
            activeURL = match.url
            return
        }
        // Auto priority: Wi-Fi LAN first (fast local), then Tailscale, then Bonjour, then Localhost
        let priority = ["wifi", "tailscale", "bonjour", "localhost"]
        for k in priority {
            if let match = endpoints.first(where: { $0.kind == k }) {
                activeURL = match.url
                return
            }
        }
        activeURL = "http://127.0.0.1:7777/?key=\(keyedQuery())"
    }

    private func keyedQuery() -> String { accessKey }

    nonisolated static func discoverEndpoints(key: String) -> [NetworkEndpoint] {
        var out: [NetworkEndpoint] = []

        if let wifiIP = resolveLocalLANIP() {
            out.append(NetworkEndpoint(
                kind: "wifi",
                label: "Same Wi-Fi",
                detail: wifiIP,
                host: wifiIP,
                url: "http://\(wifiIP):7777/?key=\(key)"
            ))
        }

        if let bonjourHost = resolveBonjourHost() {
            out.append(NetworkEndpoint(
                kind: "bonjour",
                label: "Local Hostname",
                detail: bonjourHost,
                host: bonjourHost,
                url: "http://\(bonjourHost):7777/?key=\(key)"
            ))
        }

        if let tsIP = resolveTailscaleIP() {
            out.append(NetworkEndpoint(
                kind: "tailscale",
                label: "Tailscale",
                detail: tsIP,
                host: tsIP,
                url: "http://\(tsIP):7777/?key=\(key)"
            ))
        }

        out.append(NetworkEndpoint(
            kind: "localhost",
            label: "This Mac",
            detail: "127.0.0.1",
            host: "127.0.0.1",
            url: "http://127.0.0.1:7777/?key=\(key)"
        ))
        return out
    }

    nonisolated private static func resolveBonjourHost() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil")
        p.arguments = ["--get", "LocalHostName"]
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        if (try? p.run()) != nil {
            let s = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            p.waitUntilExit()
            if !s.isEmpty { return "\(s).local" }
        }
        let h = ProcessInfo.processInfo.hostName
        if !h.isEmpty { return h.hasSuffix(".local") ? h : "\(h).local" }
        return nil
    }

    nonisolated private static func resolveLocalLANIP() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }

        var candidates: [(iface: String, ip: String)] = []
        var cur = list
        while let a = cur {
            defer { cur = a.pointee.ifa_next }
            guard let addr = a.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(a.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            let name = String(cString: a.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue }

            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                           &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: buf)
                if !ip.hasPrefix("169.254.") {
                    candidates.append((name, ip))
                }
            }
        }
        return candidates.sorted { $0.iface < $1.iface }.first?.ip
    }

    nonisolated private static func resolveTailscaleIP() -> String? {
        let cli = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
        if FileManager.default.fileExists(atPath: cli) {
            let p = Process(); p.executableURL = URL(fileURLWithPath: cli)
            p.arguments = ["ip", "-4"]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
            if (try? p.run()) != nil {
                let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                p.waitUntilExit()
                for raw in out.split(separator: "\n") {
                    let s = raw.trimmingCharacters(in: .whitespaces)
                    if s.range(of: #"^100\.\d{1,3}\.\d{1,3}\.\d{1,3}$"#, options: .regularExpression) != nil { return s }
                }
            }
        }
        var list: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&list) == 0 {
            defer { freeifaddrs(list) }
            var cur = list
            while let a = cur {
                defer { cur = a.pointee.ifa_next }
                guard let addr = a.pointee.ifa_addr,
                      addr.pointee.sa_family == UInt8(AF_INET),
                      String(cString: a.pointee.ifa_name).hasPrefix("utun") else { continue }
                var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                               &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: buf)
                    if ip.hasPrefix("100.") { return ip }
                }
            }
        }
        return nil
    }

    // MARK: - Devices Registry

    private func loadDevices() {
        if let saved = UserDefaults.standard.stringArray(forKey: "sonoris.revokedDeviceIDs") {
            revokedDeviceIDs = Set(saved)
        }
        guard let data = UserDefaults.standard.data(forKey: "sonoris.devices"),
              let list = try? JSONDecoder().decode([DeviceRecord].self, from: data) else { return }
        devices = list.filter { !$0.revoked && !revokedDeviceIDs.contains($0.id) }
    }

    private func saveDevices() {
        if let data = try? JSONEncoder().encode(devices) {
            UserDefaults.standard.set(data, forKey: "sonoris.devices")
        }
    }

    private func saveRevokedDevices() {
        UserDefaults.standard.set(Array(revokedDeviceIDs), forKey: "sonoris.revokedDeviceIDs")
    }

    func isDeviceRevoked(_ id: String?) -> Bool {
        guard let id, !id.isEmpty else { return false }
        return revokedDeviceIDs.contains(id) || (devices.first(where: { $0.id == id })?.revoked ?? false)
    }

    func unrevokeDevice(_ id: String) {
        if revokedDeviceIDs.remove(id) != nil {
            saveRevokedDevices()
        }
    }

    func touchDevice(id: String?, name: String?, userAgent: String?, ip: String?, pwa: Bool?, online: Bool? = nil) {
        guard let id, !id.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        let ua = userAgent ?? ""
        let parsed = Self.parseUA(ua)
        var ipStr = ip ?? "127.0.0.1"
        if ipStr.hasPrefix("::ffff:") { ipStr = String(ipStr.dropFirst(7)) }
        let transport: String
        if ipStr == "127.0.0.1" || ipStr == "::1" { transport = "Localhost" }
        else if ipStr.hasPrefix("100.") { transport = "Tailscale" }
        else { transport = "Wi-Fi" }

        if let idx = devices.firstIndex(where: { $0.id == id }) {
            if let name, !name.isEmpty { devices[idx].name = name }
            if !ipStr.isEmpty { devices[idx].ip = ipStr; devices[idx].transport = transport }
            if let pwa { devices[idx].pwa = pwa }
            devices[idx].lastSeen = now
            if let online { devices[idx].online = online }
        } else {
            let defaultName = (name?.isEmpty == false ? name! : nil)
                ?? (pwa == true ? "\(parsed.platform) PWA" : "\(parsed.platform) · \(parsed.browser)")
            let rec = DeviceRecord(
                id: id,
                name: defaultName,
                platform: parsed.platform,
                browser: parsed.browser,
                pwa: pwa ?? false,
                ip: ipStr,
                transport: transport,
                firstSeen: now,
                lastSeen: now,
                online: online ?? false,
                revoked: false
            )
            devices.insert(rec, at: 0)
        }
        saveDevices()
    }

    func syncOnlineDevices(_ activeIDs: Set<String>) {
        var changed = false
        for i in devices.indices {
            let isOn = activeIDs.contains(devices[i].id) && !devices[i].revoked
            if devices[i].online != isOn {
                devices[i].online = isOn
                changed = true
            }
        }
        if changed { saveDevices() }
    }

    func renameDevice(id: String, name: String) {
        guard let idx = devices.firstIndex(where: { $0.id == id }) else { return }
        devices[idx].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        saveDevices()
    }

    func revokeDevice(id: String) {
        removeDevice(id: id)
    }

    func removeDevice(id: String) {
        revokedDeviceIDs.insert(id)
        saveRevokedDevices()
        devices.removeAll { $0.id == id }
        saveDevices()
        Task { await hub.disconnectDevice(id) }
    }

    func devicesJSON() -> String {
        let enc = JSONEncoder()
        if let d = try? enc.encode(devices), let s = String(data: d, encoding: .utf8) { return s }
        return "[]"
    }

    func airPlayJSON() async -> String {
        let list: [AirPlayDeviceInfo] = isDemoMode ? [
            AirPlayDeviceInfo(name: "M2 MacBook Air", kind: "computer", selected: true, available: true, volume: 68),
            AirPlayDeviceInfo(name: "Living Room HomePod", kind: "HomePod", selected: false, available: true, volume: 55),
            AirPlayDeviceInfo(name: "Studio AirPods Pro", kind: "Bluetooth device", selected: false, available: true, volume: 40),
        ] : await Task.detached { self.music.airPlayDevices() }.value
        if let d = try? JSONEncoder().encode(list), let s = String(data: d, encoding: .utf8) { return s }
        return "[]"
    }

    func setAirPlay(name: String, selected: Bool?, volume: Int?, exclusive: Bool) async -> String {
        if !isDemoMode {
            do {
                if let selected {
                    try await Task.detached { try self.music.setAirPlayDevice(name: name, selected: selected, exclusive: exclusive) }.value
                }
                if let volume {
                    try await Task.detached { try self.music.setAirPlayVolume(name: name, volume: volume) }.value
                }
            } catch {
                NSLog("[Sonoris] AirPlay update failed: \(error)")
            }
        }
        return await airPlayJSON()
    }

    nonisolated private static func parseUA(_ ua: String) -> (platform: String, browser: String) {
        let l = ua.lowercased()
        let platform: String
        if l.contains("iphone") { platform = "iPhone" }
        else if l.contains("ipad") { platform = "iPad" }
        else if l.contains("macintosh") || l.contains("mac os") { platform = "Mac" }
        else if l.contains("android") { platform = "Android" }
        else { platform = "Web Client" }

        let browser: String
        if l.contains("crios") || l.contains("chrome") { browser = "Chrome" }
        else if l.contains("fxios") || l.contains("firefox") { browser = "Firefox" }
        else if l.contains("edg") { browser = "Edge" }
        else if l.contains("safari") { browser = "Safari" }
        else { browser = "Browser" }
        return (platform, browser)
    }

    // MARK: - Poll tick

    private func tick() async -> TimeInterval {
        let running = music.isRunning()
        musicRunning = running
        accessibilityOK = music.isAccessibilityTrusted(prompt: false)
        tickNo &+= 1

        var snap = await Task.detached { self.music.poll() }.value
        let hadError = !snap.connected && running
        if hadError && !automationDenied { automationDenied = true }
        if snap.connected && automationDenied { automationDenied = false }

        // Prevent slider, play-state, and track snap-back during active grace windows
        if Date() < seekGraceUntil { snap.position = optimisticPosition }
        if Date() < volumeGraceUntil { snap.volume = optimisticVolume }
        if Date() < stateGraceUntil { snap.state = optimisticState }
        if Date() < trackGraceUntil, let opt = optimisticTrack {
            if let cur = snap.track, (cur.id == opt.id || cur.name == opt.name) {
                trackGraceUntil = .distantPast
                optimisticTrack = nil
            } else {
                snap.track = opt
                snap.state = .playing
                if snap.position <= 0 { snap.position = optimisticPosition }
            }
        }

        let curCatalogMeta: CatalogMeta? = {
            if let q = queue, q.active, let k = q.ids[safe: q.index], k.hasPrefix("cat|") {
                return catalogQueueMeta[k] ?? activePreviewTrack
            }
            return activePreviewTrack
        }()
        if var t = snap.track,
           t.artist.isEmpty && (t.name.hasSuffix(".m4a") || t.name.hasSuffix(".mp3") || t.name.contains("mzaf_")),
           let meta = curCatalogMeta {
            activePreviewTrack = meta
            t = Track(
                id: meta.id, playlistID: "cat", name: meta.n, artist: meta.a,
                album: meta.al, albumArtist: meta.a, genre: meta.genre ?? "",
                duration: t.duration > 0 ? t.duration : 30.0,
                trackNumber: 1, discNumber: 1, favorited: t.favorited
            )
            snap.track = t
        } else if (snap.state == .stopped && (queue == nil || queue?.active == false) && Date().timeIntervalSince(lastHandoff) > 3.5)
                    || (snap.track != nil && !(snap.track!.artist.isEmpty) && snap.track?.id != activePreviewTrack?.id) {
            activePreviewTrack = nil
        }

        var nextDelay: TimeInterval = snap.state == .playing ? 1.2 : 2.2
        if let q = queue, q.active {
            if Date().timeIntervalSince(lastHandoff) >= 3.5 {
                reconcileQueue(snap, q: q)
            }
            if snap.state == .playing, let t = snap.track, snap.repeat != .one {
                let hasNext = (q.index + 1 < q.ids.count) || (snap.repeat == .all && !q.ids.isEmpty) || snap.shuffle
                if hasNext {
                    let remaining = t.duration - snap.position
                    let mode = autoMixMode
                    let fadeDur: Double
                    if mode == "crossfade" {
                        fadeDur = Double(crossfadeSec)
                    } else if mode == "automix" {
                        let g = t.genre.lowercased()
                        if g.contains("electronic") || g.contains("dance") || g.contains("house") || g.contains("ambient") || g.contains("techno") {
                            fadeDur = 7.0
                        } else if g.contains("classical") || g.contains("acoustic") || g.contains("jazz") {
                            fadeDur = 3.0
                        } else {
                            fadeDur = 5.0
                        }
                    } else {
                        fadeDur = 0
                    }

                    if fadeDur > 0 && t.duration >= 40 && remaining <= fadeDur && remaining > 0.7 {
                        let frac = max(0, min(1, remaining / fadeDur))
                        let targetVol = Int((18.0 + 82.0 * frac).rounded())
                        fadeActiveTrackID = t.id
                        Task.detached { try? self.music.setMusicSoundVolume(targetVol) }
                        nextDelay = 0.25
                        if remaining <= 1.1 {
                            advanceQueueAtBoundary(snap: snap, q: q)
                            rampMusicVolumeBackIn()
                            nextDelay = 0.6
                        }
                    } else {
                        if fadeActiveTrackID != "" && fadeActiveTrackID != t.id {
                            fadeActiveTrackID = ""
                            rampMusicVolumeBackIn()
                        }
                        if remaining < 5 { nextDelay = 0.3 }
                        if remaining > 0 && remaining < 0.85 {
                            advanceQueueAtBoundary(snap: snap, q: q)
                            nextDelay = 0.6
                        }
                    }
                }
            }
        }
        snapshot = snap

        // Refresh network endpoints periodically in case Wi-Fi or Tailscale comes online
        if Date().timeIntervalSince(lastNetRefresh) > 15 {
            lastNetRefresh = Date()
            let curKey = accessKey
            Task.detached { [weak self] in
                let eps = Self.discoverEndpoints(key: curKey)
                await self?.applyEndpoints(eps)
            }
        }

        // artwork + Smart Auto-EQ on track change
        let curID = snap.track?.id ?? ""
        if curID != lastArtworkID {
            lastArtworkID = curID
            prefetchArtwork()
        }
        if let t = snap.track, t.id != lastAutoEQTrackID {
            lastAutoEQTrackID = t.id
            eqManualOverrideTrackID = ""
            if eqAutoEnabled {
                Task { [weak self] in await self?.runSmartAutoEQ(for: t) }
            }
        }

        let onlineIDs = await hub.activeDeviceIDs
        syncOnlineDevices(onlineIDs)
        clientCount = await hub.count
        pushState(force: curID != lastBroadcastTrackID || snap.state != lastBroadcastState)
        return nextDelay
    }

    private func advanceQueueAtBoundary(snap: PlayerSnapshot, q: PlayQueue) {
        let targetIdx: Int
        if snap.shuffle && q.ids.count > 1 {
            let candidates = q.ids.indices.filter { $0 != q.index }
            targetIdx = candidates.randomElement() ?? ((q.index + 1) % q.ids.count)
        } else if q.index + 1 < q.ids.count {
            targetIdx = q.index + 1
        } else if snap.repeat == .all && !q.ids.isEmpty {
            targetIdx = 0
        } else {
            return
        }
        let targetKey = q.ids[targetIdx]
        queue?.index = targetIdx
        fireHandoff(key: targetKey)
    }

    private func fireHandoff(key: String) {
        lastHandoff = Date()
        if key == handoffKey { handoffTries += 1 } else { handoffKey = key; handoffTries = 1 }
        if handoffTries > 4 { queue?.active = false; return }
        NSLog("[Sonoris] handoff -> %@ (try %d)", key, handoffTries)

        if key.hasPrefix("cat|") {
            guard let cat = catalogQueueMeta[key] else { return }
            lastHandoff = Date().addingTimeInterval(3.5) // extra grace for AX catalog navigation
            if !music.isAccessibilityTrusted(prompt: false), let preview = cat.preview, !preview.isEmpty {
                activePreviewTrack = cat
                Task.detached { try? self.music.playStreamURL(preview) }
            } else {
                Task.detached {
                    _ = self.music.performCatalogAction(url: cat.url, trackName: cat.n, action: .play)
                }
            }
        } else {
            activePreviewTrack = nil
            let (pl, id) = splitKey(key)
            Task {
                try? await Task.detached { try self.music.playTrack(id: id, inPlaylist: pl) }.value
                _ = await self.tick()
            }
        }
    }

    private func reconcileQueue(_ s: PlayerSnapshot, q: PlayQueue) {
        guard q.active else { return }
        let curID = s.track?.id ?? ""
        let curName = s.track?.name.lowercased() ?? ""

        if s.track == nil || s.state == .stopped {
            mismatched += 1
            if mismatched >= 3 {
                mismatched = 0
                let cur = q.index
                let next = (cur < q.ids.count && lastConfirmedPlayKey == q.ids[cur]) ? cur + 1 : cur
                if next < q.ids.count {
                    fireHandoff(key: q.ids[next])
                } else {
                    queue?.active = false
                }
            }
            return
        }

        func keyMatchesCurrent(_ key: String) -> Bool {
            if key.hasPrefix("cat|") {
                guard let cat = catalogQueueMeta[key] else { return false }
                return !curName.isEmpty && (curName == cat.n.lowercased() || curName.contains(cat.n.lowercased()) || cat.n.lowercased().contains(curName))
            }
            return splitKey(key).1 == curID
        }

        if let expectedKey = q.ids[safe: q.index], keyMatchesCurrent(expectedKey) {
            mismatched = 0
            handoffTries = 0
            lastConfirmedPlayKey = expectedKey
        } else if let idx = q.ids.firstIndex(where: { keyMatchesCurrent($0) }) {
            queue?.index = idx
            mismatched = 0
            handoffTries = 0
            lastConfirmedPlayKey = q.ids[idx]
        } else {
            mismatched += 1
            if mismatched > 5 { queue?.active = false }
        }
    }

    // MARK: - State Push

    nonisolated func helloJSON() -> String {
        "{\"t\":\"hello\"}"
    }

    func stateJSON() -> String {
        let s = snapshot
        var dict: [String: Any] = [
            "t": "state",
            "s": [
                "connected": s.connected,
                "state": s.state.rawValue,
                "pos": s.position,
                "vol": s.volume,
                "mute": s.mute,
                "shuffle": s.shuffle,
                "repeat": s.repeat.rawValue,
                "eq": eqEnabledKnown,
                "autoEQ": eqAutoEnabled,
                "eqProfile": eq.preset,
                "eqProfileName": eq.profileName,
                "eqReason": eq.autoReason,
                "autoMix": autoMixMode,
                "crossfadeSec": crossfadeSec
            ],
            "clients": clientCount
        ]
        if let t = s.track {
            dict["tr"] = [
                "id": t.id,
                "pl": normPlaylist(t.playlistID),
                "n": t.name,
                "a": t.artist,
                "al": t.album,
                "aa": t.albumArtist,
                "g": t.genre,
                "d": t.duration,
                "tn": t.trackNumber,
                "dn": t.discNumber,
                "fav": t.favorited
            ]
        } else {
            dict["tr"] = NSNull()
        }
        if let q = queue {
            var catDict: [String: Any] = [:]
            for k in q.ids where k.hasPrefix("cat|") {
                if let c = catalogQueueMeta[k] {
                    catDict[k] = [
                        "id": c.id, "n": c.n, "a": c.a, "al": c.al,
                        "d": c.d, "art": c.art, "url": c.url
                    ]
                }
            }
            dict["q"] = [
                "label": q.label,
                "ids": q.ids,
                "index": q.index,
                "active": q.active,
                "cat": catDict
            ]
        } else {
            dict["q"] = NSNull()
        }
        if let data = try? JSONSerialization.data(withJSONObject: dict),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "{\"t\":\"state\"}"
    }

    func pushState(force: Bool = false) {
        let s = snapshot
        let trackID = s.track?.id ?? ""
        if force || s.state != lastBroadcastState || trackID != lastBroadcastTrackID {
            lastBroadcastState = s.state
            lastBroadcastTrackID = trackID
            let msg = stateJSON()
            Task { await hub.broadcast(.text(msg)) }
            return
        }
        let msg = "{\"t\":\"pos\",\"p\":\(s.position),\"st\":\"\(s.state.rawValue)\"}"
        Task { await hub.broadcast(.text(msg)) }
    }

    // MARK: - Artwork

    nonisolated(unsafe) private let artCache = NSCache<NSString, NSData>()
    nonisolated private let artDir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sonoris/art", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private func prefetchArtwork() {
        guard let t = snapshot.track else { currentArtwork = nil; return }
        let pid = t.id, pl = t.playlistID
        Task {
            let data = await self.sizedArtwork(trackID: pid, playlist: pl, width: 600)
            self.currentArtwork = data.flatMap { NSImage(data: $0) }
        }
    }

    func sizedArtwork(trackID: String, playlist: String, width: Int) async -> Data? {
        if isDemoMode {
            return Self.demoArtwork(trackID: trackID, maxDim: width)
        }
        let w = [96, 160, 300, 600, 1200].first(where: { $0 >= width }) ?? 600
        if trackID == "__playlist__" {
            let pKey = "plart|\(playlist)|\(w)" as NSString
            if let d = artCache.object(forKey: pKey) { return d as Data }
            let pFile = artDir.appendingPathComponent("pl_\(abs(pKey.hashValue)).jpg")
            if let d = try? Data(contentsOf: pFile) {
                artCache.setObject(d as NSData, forKey: pKey)
                return d
            }
            let raw = await Task.detached { self.music.playlistArtwork(forPlaylistID: playlist)?.0 }.value
            guard let bytes = raw, let jpg = Self.jpegData(from: bytes, maxDim: w) else { return nil }
            artCache.setObject(jpg as NSData, forKey: pKey)
            try? jpg.write(to: pFile, options: .atomic)
            return jpg
        }
        let meta = tracks["\(playlist)|\(trackID)"]
            ?? tracks["library|\(trackID)"]
            ?? tracks.values.first(where: { $0.i == trackID })
        let isCurrent = snapshot.track?.id == trackID

        var key = "\(playlist)|\(trackID)|\(w)"
        var mrInfo: (data: Data, id: String)? = nil
        if isCurrent {
            let expT = meta?.n ?? snapshot.track?.name
            let expA = meta?.a ?? snapshot.track?.artist
            mrInfo = await Task.detached { MediaRemote.artwork(expectedTitle: expT, expectedArtist: expA) }.value
            if let mrInfo, !mrInfo.id.isEmpty { key += "|\(mrInfo.id)" }
        }
        let nsKey = key as NSString
        if let d = artCache.object(forKey: nsKey) { return d as Data }
        let file = artDir.appendingPathComponent("\(abs(nsKey.hashValue)).jpg")
        if let d = try? Data(contentsOf: file) {
            artCache.setObject(d as NSData, forKey: nsKey)
            return d
        }

        var raw: Data? = mrInfo?.data
        if raw == nil {
            raw = await Task.detached { self.music.itLibraryArtwork(trackID: trackID) }.value
        }
        if raw == nil, let meta, !meta.al.isEmpty || !meta.n.isEmpty {
            raw = await itunesAlbumArt(artist: meta.a, album: meta.al, track: meta.n, width: w)
        }
        if raw == nil,
           let artStr = catalogQueueMeta["cat|\(trackID)"]?.art ?? (activePreviewTrack?.id == trackID ? activePreviewTrack?.art : nil),
           !artStr.isEmpty {
            let sized = artStr.replacingOccurrences(of: "300x300bb", with: "\(min(w, 600))x\(min(w, 600))bb")
            if let u = URL(string: sized), let (data, _) = try? await URLSession.shared.data(from: u), !data.isEmpty {
                raw = data
            }
        }
        if raw == nil {
            raw = await Task.detached { self.music.artwork(forTrackID: trackID, inPlaylist: playlist)?.0 }.value
        }
        guard let bytes = raw, let jpg = Self.jpegData(from: bytes, maxDim: w) else { return nil }
        artCache.setObject(jpg as NSData, forKey: nsKey)
        try? jpg.write(to: file, options: .atomic)
        return jpg
    }

    nonisolated private static let itunesThrottle = AsyncSemaphore(limit: 3)

    nonisolated private func itunesAlbumArt(artist: String, album: String, track: String, width: Int) async -> Data? {
        let norm: (String) -> String = { s in
            var t = s.lowercased()
            while let r = t.range(of: #"[\(\[].*?[\)\]]"#, options: .regularExpression) { t.removeSubrange(r) }
            for sep in [" - single", " - ep", " deluxe", " remastered", " edition", " feat.", " feat ", " ft.", " & "] {
                if let r = t.range(of: sep) { t.removeSubrange(r.lowerBound..<t.endIndex) }
            }
            t = t.replacingOccurrences(of: "/", with: " ").replacingOccurrences(of: "  ", with: " ")
            return t.trimmingCharacters(in: .whitespaces)
        }
        let cleanAlbum = norm(album)
        let wantArtist = norm(artist)

        func fetch(_ term: String, entity: String) async -> [[String: Any]] {
            await Self.itunesThrottle.acquire()
            defer { Task { await Self.itunesThrottle.release() } }
            guard var c = URLComponents(string: "https://itunes.apple.com/search") else { return [] }
            c.queryItems = [.init(name: "term", value: term),
                            .init(name: "entity", value: entity),
                            .init(name: "media", value: "music"),
                            .init(name: "limit", value: "5")]
            guard let url = c.url else { return [] }
            for attempt in 0..<2 {
                if let (data, resp) = try? await URLSession.shared.data(from: url) {
                    if let http = resp as? HTTPURLResponse, http.statusCode == 429 || http.statusCode == 403 {
                        if attempt == 0 { try? await Task.sleep(nanoseconds: 350_000_000); continue }
                        return []
                    }
                    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let results = obj["results"] as? [[String: Any]] {
                        return results
                    }
                }
                if attempt == 0 { try? await Task.sleep(nanoseconds: 200_000_000) }
            }
            return []
        }
        func artistOK(_ r: [String: Any]) -> Bool {
            let ra = norm(r["artistName"] as? String ?? "")
            return wantArtist.isEmpty || ra.isEmpty || ra.contains(wantArtist) || wantArtist.contains(ra)
        }
        func dl(_ r: [String: Any]) async -> Data? {
            guard let art = r["artworkUrl100"] as? String, !art.isEmpty else { return nil }
            let sized = art.replacingOccurrences(of: "100x100bb", with: "\(min(width, 600))x\(min(width, 600))bb")
            guard let u = URL(string: sized),
                  let (img, _) = try? await URLSession.shared.data(from: u) else { return nil }
            return img
        }

        var results = cleanAlbum.isEmpty ? [] : await fetch("\(artist) \(cleanAlbum)", entity: "album")
        if let r = results.first(where: { norm($0["collectionName"] as? String ?? "") == cleanAlbum && artistOK($0) })
                ?? results.first(where: artistOK), let d = await dl(r) { return d }
        results = await fetch("\(artist) \(track)", entity: "song")
        if let r = results.first(where: artistOK) ?? results.first, let d = await dl(r) { return d }
        return nil
    }

    nonisolated static func jpegData(from data: Data, maxDim: Int) -> Data? {
        guard let img = NSImage(data: data) else { return nil }
        let size = img.size
        guard size.width > 0 else { return nil }
        let scale = min(1.0, Double(maxDim) / max(size.width, size.height))
        let target = NSSize(width: size.width * scale, height: size.height * scale)
        let out = NSImage(size: target)
        out.lockFocus()
        img.draw(in: NSRect(origin: .zero, size: target))
        out.unlockFocus()
        guard let tiff = out.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82])
    }

    // MARK: - Library

    func refreshLibraryIfStale() {
        guard Date().timeIntervalSince(lastLibraryFetch) >= 120 else { return }
        lastLibraryFetch = Date()
        Task { await refreshLibrary(force: true) }
    }

    func refreshLibrary(force: Bool) async {
        if isDemoMode {
            loadDemoLibrary()
            return
        }
        if !force, Date().timeIntervalSince(lastLibraryFetch) < 120 { return }
        lastLibraryFetch = Date()

        let result = await Task.detached {
            self.music.fetchLibraryViaITLibrary() ?? self.music.fetchLibraryViaAppleScript()
        }.value
        if let result {
            if !result.libraryPID.isEmpty { libraryPID = result.libraryPID }
            tracks = result.tracks
            libraryOrder = result.libraryOrder
            playlists = result.playlists
            libraryCount = result.libraryOrder.count

            let payload = LibraryPayload(tracks: result.tracks, library: result.libraryOrder, playlists: result.playlists)
            if let data = try? JSONEncoder().encode(payload),
               let jsonStr = String(data: data, encoding: .utf8) {
                cachedLibraryJSON = jsonStr
            }
            Task { await hub.broadcast(.text("{\"t\":\"library\"}")) }
        }
    }

    func libraryJSON() -> String {
        cachedLibraryJSON
    }

    // MARK: - Curated 22-Profile EQ & Smart Auto-EQ

    func refreshEQ() async {
        var windowStateOK = false
        if !eqPrimed {
            eqPrimed = true
            if let ws = await Task.detached(operation: { MusicController.shared.eqWindowState(openIfNeeded: true) }).value {
                eqEnabledKnown = ws.on
                eqWindowModeIsManual = (ws.preset == "Manual")
                windowStateOK = true
            }
        } else if let ws = await Task.detached(operation: { MusicController.shared.eqWindowState(openIfNeeded: false) }).value {
            eqEnabledKnown = ws.on
            eqWindowModeIsManual = (ws.preset == "Manual")
            windowStateOK = true
        }

        if let r = await Task.detached(operation: { MusicController.shared.readEQ() }).value {
            if !windowStateOK {
                eqEnabledKnown = r.enabled
            }
            let matched = EQCatalog.matchingProfile(preamp: r.preamp, bands: r.bands)
            let resolvedID = matched?.id ?? "custom"
            let resolvedName = matched?.name ?? "Custom"
            eqActiveProfileID = resolvedID
            eq = EQState(
                enabled: r.enabled,
                preamp: r.preamp,
                bands: r.bands,
                preset: resolvedID,
                profileName: resolvedName,
                autoEQ: eqAutoEnabled,
                autoReason: eq.autoReason
            )
        }
    }

    func eqJSON() -> String {
        let dict: [String: Any] = [
            "enabled": eq.enabled,
            "preamp": eq.preamp,
            "bands": eq.bands,
            "preset": eq.preset,
            "profileName": eq.profileName,
            "autoEQ": eqAutoEnabled,
            "autoReason": eq.autoReason,
            "fallback": eqFallbackID,
            "profiles": EQCatalog.profiles.map { p in
                [
                    "id": p.id,
                    "name": p.name,
                    "category": p.category,
                    "description": p.description,
                    "tags": p.tags,
                    "preamp": p.preamp,
                    "bands": p.bands
                ] as [String: Any]
            }
        ]
        if let d = try? JSONSerialization.data(withJSONObject: dict),
           let s = String(data: d, encoding: .utf8) {
            return s
        }
        return "{}"
    }

    func applyEQ(enabled: Bool? = nil, preamp: Double? = nil,
                 band: (Int, Double)? = nil, profileID: String? = nil,
                 autoEQ: Bool? = nil, fallbackID: String? = nil, action: String? = nil) async {
        do {
            if let fallbackID, EQCatalog.profile(id: fallbackID) != nil {
                eqFallbackID = fallbackID
            }
            if action == "flatten" {
                if let tid = snapshot.track?.id { eqManualOverrideTrackID = tid }
                let flat = EQCatalog.profile(id: "reference-flat")!
                if !isDemoMode {
                    if !eqWindowModeIsManual {
                        if (try? await Task.detached { try self.music.setEQEnabled(true, ensureManual: true) }.value) != nil {
                            eqEnabledKnown = true
                            eqWindowModeIsManual = true
                        }
                    }
                    try await Task.detached { try self.music.writeManual(preamp: flat.preamp, bands: flat.bands) }.value
                }
                eqActiveProfileID = flat.id
                eq.preset = flat.id
                eq.profileName = flat.name
                eq.preamp = flat.preamp
                eq.bands = flat.bands
                eq.autoReason = "Flattened to 0 dB"
                pushState(force: true)
                let eqMsg = "{\"t\":\"eq\",\"eq\":\(eqJSON())}"
                Task { await hub.broadcast(.text(eqMsg)) }
                return
            }
            if action == "rematch" {
                eqManualOverrideTrackID = ""
                if let t = snapshot.track {
                    if isDemoMode {
                        let m = SmartEQEngine.match(TrackEQInput(title: t.name, artist: t.artist, album: t.album, genre: t.genre), fallbackID: eqFallbackID)
                        eqActiveProfileID = m.profile.id
                        eq.preset = m.profile.id
                        eq.profileName = m.profile.name
                        eq.preamp = m.profile.preamp
                        eq.bands = m.profile.bands
                        eq.autoReason = m.reason
                        pushState(force: true)
                        let eqMsg = "{\"t\":\"eq\",\"eq\":\(eqJSON())}"
                        Task { await hub.broadcast(.text(eqMsg)) }
                        return
                    }
                    await runSmartAutoEQ(for: t)
                    return
                }
            }
            if let autoEQ {
                eqAutoEnabled = autoEQ
                eq.autoEQ = autoEQ
                if autoEQ {
                    eqManualOverrideTrackID = ""
                    if !isDemoMode && !eqEnabledKnown {
                        try await Task.detached { try self.music.setEQEnabled(true, ensureManual: true) }.value
                        eqEnabledKnown = true
                        eqWindowModeIsManual = true
                    }
                    if let t = snapshot.track, !isDemoMode {
                        await runSmartAutoEQ(for: t)
                        pushState(force: true)
                        return
                    }
                }
            }

            if let profileID, let profile = EQCatalog.profile(id: profileID) {
                if let tid = snapshot.track?.id { eqManualOverrideTrackID = tid }
                if !isDemoMode {
                    if !eqEnabledKnown || !eqWindowModeIsManual {
                        if (try? await Task.detached { try self.music.setEQEnabled(true, ensureManual: true) }.value) != nil {
                            eqEnabledKnown = true
                            eqWindowModeIsManual = true
                        }
                    }
                    try await Task.detached {
                        try self.music.writeManual(preamp: profile.preamp, bands: profile.bands)
                    }.value
                } else {
                    eqEnabledKnown = true
                    eq.enabled = true
                }
                eqActiveProfileID = profile.id
                eq.preset = profile.id
                eq.profileName = profile.name
                eq.preamp = profile.preamp
                eq.bands = profile.bands
                eq.autoReason = eqAutoEnabled ? "Manual selection for this track" : "Selected manually"
            } else {
                if let enabled {
                    if !isDemoMode {
                        try await Task.detached { try self.music.setEQEnabled(enabled, ensureManual: enabled) }.value
                    }
                    eqEnabledKnown = enabled
                    eq.enabled = enabled
                    if enabled { eqWindowModeIsManual = true }
                }
                let write = band ?? preamp.map { (0, $0) }
                if let write {
                    if let tid = snapshot.track?.id { eqManualOverrideTrackID = tid }
                    if !isDemoMode {
                        if !eqWindowModeIsManual {
                            if (try? await Task.detached { try self.music.setEQEnabled(true, ensureManual: true) }.value) != nil {
                                eqEnabledKnown = true
                                eqWindowModeIsManual = true
                            }
                        }
                        try await Task.detached { try self.music.setEQBand(index: write.0, value: write.1) }.value
                    }
                    if write.0 == 0 { eq.preamp = write.1 }
                    else if write.0 >= 1 && write.0 <= 10 { eq.bands[write.0 - 1] = write.1 }
                    let matched = EQCatalog.matchingProfile(preamp: eq.preamp, bands: eq.bands)
                    eqActiveProfileID = matched?.id ?? "custom"
                    eq.preset = eqActiveProfileID
                    eq.profileName = matched?.name ?? "Custom"
                    eq.autoReason = matched == nil ? "Custom curve" : "Matched \(matched!.name)"
                }
            }
            if !isDemoMode { await refreshEQ() }
            pushState(force: true)
            let eqMsg = "{\"t\":\"eq\",\"eq\":\(eqJSON())}"
            Task { await hub.broadcast(.text(eqMsg)) }
        } catch {
            NSLog("[Sonoris] EQ write failed: \(error)")
        }
    }

    private func runSmartAutoEQ(for track: Track) async {
        let meta = tracks["library|\(track.id)"] ?? tracks["\(normPlaylist(track.playlistID))|\(track.id)"]
        var genre = track.genre.isEmpty ? (meta?.g ?? "") : track.genre
        var input = TrackEQInput(title: track.name, artist: track.artist, album: track.album, genre: genre, year: meta?.y ?? 0)

        if SmartEQEngine.needsGenreEnrichment(input) {
            let cacheKey = "\(track.artist.lowercased())|\(track.name.lowercased())"
            if let cached = itunesGenreCache[cacheKey] {
                genre = cached
            } else if let fetched = await lookupItunesGenre(artist: track.artist, track: track.name) {
                itunesGenreCache[cacheKey] = fetched
                genre = fetched
            }
            input = TrackEQInput(title: track.name, artist: track.artist, album: track.album, genre: genre, year: meta?.y ?? 0)
        }

        // Bail if track changed while fetching iTunes metadata
        guard snapshot.track?.id == track.id, eqAutoEnabled else { return }

        let match = SmartEQEngine.match(input, fallbackID: eqFallbackID)
        let profile = match.profile

        if !eqEnabledKnown || !eqWindowModeIsManual {
            if (try? await Task.detached { try self.music.setEQEnabled(true, ensureManual: true) }.value) != nil {
                eqEnabledKnown = true
                eq.enabled = true
                eqWindowModeIsManual = true
            }
        }
        try? await Task.detached {
            try self.music.writeManual(preamp: profile.preamp, bands: profile.bands)
        }.value

        eqActiveProfileID = profile.id
        eq.preset = profile.id
        eq.profileName = profile.name
        eq.preamp = profile.preamp
        eq.bands = profile.bands
        eq.autoReason = match.reason
        pushState(force: true)
        let eqMsg = "{\"t\":\"eq\",\"eq\":\(eqJSON())}"
        Task { await hub.broadcast(.text(eqMsg)) }
    }

    nonisolated private func lookupItunesGenre(artist: String, track: String) async -> String? {
        guard !track.isEmpty, var c = URLComponents(string: "https://itunes.apple.com/search") else { return nil }
        c.queryItems = [.init(name: "term", value: "\(artist) \(track)"), .init(name: "entity", value: "song"),
                        .init(name: "media", value: "music"), .init(name: "limit", value: "3")]
        guard let url = c.url,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = obj["results"] as? [[String: Any]] else { return nil }
        return results.first?["primaryGenreName"] as? String
    }

    // MARK: - Play & Unified Queue

    func play(key: String, label: String, ids: [String], catalog: CatalogMeta? = nil) {
        if let catalog, key.hasPrefix("cat|") {
            catalogQueueMeta[key] = catalog
        }
        let finalIDs = ids.isEmpty ? [key] : ids
        queue = PlayQueue(label: label, ids: finalIDs,
                          index: max(0, finalIDs.firstIndex(of: key) ?? 0), active: true)
        mismatched = 0
        optimisticState = .playing
        stateGraceUntil = Date().addingTimeInterval(2.0)
        optimisticPosition = 0
        seekGraceUntil = Date().addingTimeInterval(1.5)
        snapshot.state = .playing
        snapshot.position = 0
        if let m = tracks[key] ?? tracks["library|\(splitKey(key).1)"] {
            let (pl, id) = splitKey(key)
            snapshot.track = Track(
                id: id, playlistID: pl, name: m.n, artist: m.a,
                album: m.al, albumArtist: m.aa, genre: m.g,
                duration: m.d, trackNumber: m.tn, discNumber: m.dn, favorited: false
            )
        } else if let catalog {
            snapshot.track = Track(
                id: catalog.id, playlistID: "cat", name: catalog.n, artist: catalog.a,
                album: catalog.al, albumArtist: catalog.a, genre: catalog.genre ?? "",
                duration: catalog.d, trackNumber: 1, discNumber: 1, favorited: false
            )
        }
        optimisticTrack = snapshot.track
        trackGraceUntil = Date().addingTimeInterval(4.5)
        if !fadeActiveTrackID.isEmpty {
            fadeActiveTrackID = ""
            Task.detached { try? self.music.setMusicSoundVolume(100) }
        }
        fireHandoff(key: key)
        pushState(force: true)
    }

    private func rampMusicVolumeBackIn() {
        fadeResetTask?.cancel()
        fadeResetTask = Task.detached { [weak self] in
            guard let self else { return }
            for v in [30, 50, 72, 88, 100] {
                if Task.isCancelled { return }
                try? self.music.setMusicSoundVolume(v)
                try? await Task.sleep(nanoseconds: 240_000_000)
            }
        }
    }

    func autoMixJSON() -> String {
        let d = (try? JSONSerialization.data(withJSONObject: [
            "mode": autoMixMode,
            "seconds": crossfadeSec
        ])) ?? Data("{\"mode\":\"off\",\"seconds\":6}".utf8)
        return String(data: d, encoding: .utf8) ?? "{\"mode\":\"off\",\"seconds\":6}"
    }

    func setAutoMix(mode: String?, seconds: Int?) -> String {
        if let mode, ["off", "crossfade", "automix"].contains(mode) {
            autoMixMode = mode
            if mode == "off" {
                fadeActiveTrackID = ""
                fadeResetTask?.cancel()
                Task.detached { try? self.music.setMusicSoundVolume(100) }
            }
        }
        if let seconds {
            crossfadeSec = seconds
        }
        pushState(force: true)
        return autoMixJSON()
    }

    func clearQueue() {
        if let q = queue, q.active, q.ids.indices.contains(q.index), snapshot.track != nil {
            queue = PlayQueue(label: q.label, ids: [q.ids[q.index]], index: 0, active: true)
        } else {
            queue = nil
        }
        pushState(force: true)
    }

    func queueInsert(_ key: String, next: Bool, catalog: CatalogMeta? = nil) {
        if let catalog, key.hasPrefix("cat|") {
            catalogQueueMeta[key] = catalog
        }
        guard let q = queue, q.active else {
            if let t = snapshot.track, snapshot.state != .stopped {
                let curKey = "\(normPlaylist(t.playlistID))|\(t.id)"
                queue = PlayQueue(label: "", ids: [curKey, key], index: 0, active: true)
                lastConfirmedPlayKey = curKey
                pushState(force: true)
            } else {
                play(key: key, label: "", ids: [key], catalog: catalog)
            }
            return
        }
        var ids = q.ids
        var idx = q.index
        if let ex = ids.firstIndex(of: key) {
            ids.remove(at: ex)
            if ex < idx { idx -= 1 }
            else if ex == idx { return }
        }
        ids.insert(key, at: next ? min(idx + 1, ids.count) : ids.count)
        queue = PlayQueue(label: q.label, ids: ids, index: idx, active: q.active)
        pushState(force: true)
    }

    func queueRemove(_ key: String) {
        guard let q = queue, q.active else { return }
        var ids = q.ids
        var idx = q.index
        guard let ex = ids.firstIndex(of: key), ex != idx else { return }
        ids.remove(at: ex)
        if ex < idx { idx -= 1 }
        queue = PlayQueue(label: q.label, ids: ids, index: max(0, idx), active: !ids.isEmpty)
        pushState(force: true)
    }

    func queueReorder(from: Int, to: Int) {
        guard let q = queue, q.active,
              q.ids.indices.contains(from), q.ids.indices.contains(to),
              from != to, from != q.index else { return }
        var ids = q.ids
        let item = ids.remove(at: from)
        ids.insert(item, at: to)
        var idx = q.index
        if from < idx && to >= idx { idx -= 1 }
        else if from > idx && to <= idx { idx += 1 }
        queue = PlayQueue(label: q.label, ids: ids, index: idx, active: true)
        pushState(force: true)
    }

    // MARK: - Controls

    func control(_ action: String, value: Double?, key: String? = nil) async {
        if isDemoMode {
            switch action {
            case "playpause": snapshot.state = (snapshot.state == .playing ? .paused : .playing)
            case "play": snapshot.state = .playing
            case "pause": snapshot.state = .paused
            case "seek": snapshot.position = max(0, value ?? 0)
            case "volume": snapshot.volume = max(0, min(100, Int(value ?? 0)))
            case "mute": snapshot.mute = (value ?? 0) != 0
            case "shuffle": snapshot.shuffle = (value ?? 0) != 0
            case "repeat": snapshot.repeat = value.map { $0 == 2 ? .all : ($0 == 1 ? .one : .off) } ?? .off
            case "favorite":
                if var t = snapshot.track {
                    t.favorited = (value ?? 0) != 0
                    snapshot.track = t
                }
            default: break
            }
            pushState(force: true)
            return
        }
        do {
            switch action {
            case "playpause":
                let nextState: PlayState = (snapshot.state == .playing ? .paused : .playing)
                optimisticState = nextState
                stateGraceUntil = Date().addingTimeInterval(1.1)
                snapshot.state = nextState
                pushState(force: true)
                try await task { try self.music.playpause() }
            case "next":
                if let q = queue, q.active {
                    let nextIdx: Int?
                    if snapshot.shuffle && q.ids.count > 1 {
                        nextIdx = q.ids.indices.filter { $0 != q.index }.randomElement()
                    } else if q.index + 1 < q.ids.count {
                        nextIdx = q.index + 1
                    } else if snapshot.repeat == .all && !q.ids.isEmpty {
                        nextIdx = 0
                    } else {
                        nextIdx = nil
                    }
                    if let nextIdx {
                        queue?.index = nextIdx
                        fireHandoff(key: q.ids[nextIdx])
                    } else {
                        try await task { try self.music.next() }
                    }
                } else {
                    try await task { try self.music.next() }
                }
            case "previous":
                if snapshot.position > 3.5 {
                    optimisticPosition = 0
                    seekGraceUntil = Date().addingTimeInterval(1.2)
                    try await task { try self.music.seek(0) }
                } else if let q = queue, q.active, q.index > 0 {
                    let prevIdx = q.index - 1
                    queue?.index = prevIdx
                    fireHandoff(key: q.ids[prevIdx])
                } else {
                    try await task { try self.music.previous() }
                }
            case "play":
                optimisticState = .playing
                stateGraceUntil = Date().addingTimeInterval(1.1)
                snapshot.state = .playing
                pushState(force: true)
                try await task { try self.music.play() }
            case "pause":
                optimisticState = .paused
                stateGraceUntil = Date().addingTimeInterval(1.1)
                snapshot.state = .paused
                pushState(force: true)
                try await task { try self.music.pause() }
            case "seek":
                let pos = max(0, value ?? 0)
                optimisticPosition = pos
                seekGraceUntil = Date().addingTimeInterval(1.4)
                snapshot.position = pos
                try await task { try self.music.seek(pos) }
            case "volume":
                let vol = max(0, min(100, Int(value ?? 0)))
                optimisticVolume = vol
                volumeGraceUntil = Date().addingTimeInterval(1.2)
                snapshot.volume = vol
                try await task { try self.music.setVolume(vol) }
            case "mute":
                try await task { try self.music.setMute((value ?? 0) != 0) }
            case "favorite":
                if let key {
                    let (pl, id) = splitKey(key)
                    try await task { try self.music.setFavorite(trackID: id, inPlaylist: pl, (value ?? 0) != 0) }
                } else {
                    try await task { try self.music.setFavorite((value ?? 0) != 0) }
                }
            case "shuffle":
                try await task { try self.music.setShuffle((value ?? 0) != 0) }
            case "repeat":
                let m: RepeatMode = value.map { $0 == 2 ? .all : ($0 == 1 ? .one : .off) } ?? .off
                try await task { try self.music.setRepeat(m) }
            default: break
            }
        } catch { NSLog("[Sonoris] control \(action): \(error)") }
        pushState(force: true)
    }

    private func task(_ b: @escaping () throws -> Void) async throws {
        try await Task.detached { try b() }.value
    }

    // MARK: - Catalog Search & Actions (iTunes API + Music.app AX)

    nonisolated func catalogSearch(_ q: String) async -> String {
        let trimmed = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var c = URLComponents(string: "https://itunes.apple.com/search") else { return "[]" }
        c.queryItems = [.init(name: "term", value: trimmed), .init(name: "entity", value: "song"),
                        .init(name: "media", value: "music"), .init(name: "limit", value: "18")]
        guard let url = c.url else { return "[]" }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = obj["results"] as? [[String: Any]] else { return "[]" }
            var out: [[String: Any]] = []
            out.reserveCapacity(results.count)
            for r in results {
                let art = (r["artworkUrl100"] as? String ?? "")
                    .replacingOccurrences(of: "100x100bb", with: "300x300bb")
                let dur = ((r["trackTimeMillis"] as? NSNumber)?.doubleValue ?? 0) / 1000.0
                var item: [String: Any] = [:]
                item["n"] = r["trackName"] as? String ?? ""
                item["a"] = r["artistName"] as? String ?? ""
                item["al"] = r["collectionName"] as? String ?? ""
                item["art"] = art
                item["url"] = r["trackViewUrl"] as? String ?? ""
                item["id"] = (r["trackId"] as? NSNumber)?.stringValue ?? ""
                item["d"] = dur
                item["g"] = r["primaryGenreName"] as? String ?? ""
                item["preview"] = r["previewUrl"] as? String ?? ""
                out.append(item)
            }
            let d = try JSONSerialization.data(withJSONObject: out)
            return String(data: d, encoding: .utf8) ?? "[]"
        } catch { return "[]" }
    }

    func executeCatalogAction(meta: CatalogMeta, mode: String) async -> (ok: Bool, error: String?) {
        let key = "cat|\(meta.id)"
        catalogQueueMeta[key] = meta
        if isDemoMode {
            let demoTrack = Track(
                id: meta.id, playlistID: "cat", name: meta.n, artist: meta.a,
                album: meta.al, albumArtist: meta.a, genre: meta.genre ?? "",
                duration: meta.d, trackNumber: 1, discNumber: 1, favorited: false
            )
            switch mode {
            case "play":
                snapshot.track = demoTrack
                snapshot.state = .playing
                snapshot.position = 0
                queue = PlayQueue(label: meta.al.isEmpty ? meta.n : meta.al, ids: [key], index: 0, active: true)
                pushState(force: true)
                return (true, nil)
            case "next":
                queueInsert(key, next: true, catalog: meta)
                return (true, nil)
            case "later":
                queueInsert(key, next: false, catalog: meta)
                return (true, nil)
            default:
                return (false, "unsupported")
            }
        }
        guard music.isAccessibilityTrusted(prompt: false) else {
            if mode == "play", let preview = meta.preview, !preview.isEmpty {
                activePreviewTrack = meta
                lastHandoff = Date().addingTimeInterval(3.5)
                try? await Task.detached { try self.music.playStreamURL(preview) }.value
                queue = PlayQueue(label: meta.al.isEmpty ? meta.n : meta.al, ids: [key], index: 0, active: true)
                lastConfirmedPlayKey = key
                pushState(force: true)
                return (true, "preview_fallback")
            }
            if (mode == "next" || mode == "later"), let preview = meta.preview, !preview.isEmpty {
                queueInsert(key, next: mode == "next", catalog: meta)
                return (true, "preview_fallback")
            }
            return (false, "accessibility_required")
        }
        switch mode {
        case "play":
            let ok = await Task.detached {
                self.music.performCatalogAction(url: meta.url, trackName: meta.n, action: .play)
            }.value
            if ok {
                let finalIDs = [key]
                queue = PlayQueue(label: meta.al.isEmpty ? meta.n : meta.al, ids: finalIDs, index: 0, active: true)
                lastConfirmedPlayKey = key
                lastHandoff = Date()
                pushState(force: true)
            }
            return (ok, ok ? nil : "catalog_failed")
        case "next":
            queueInsert(key, next: true, catalog: meta)
            return (true, nil)
        case "later":
            queueInsert(key, next: false, catalog: meta)
            return (true, nil)
        case "add":
            let ok = await Task.detached {
                self.music.performCatalogAction(url: meta.url, trackName: meta.n, action: .addToLibrary)
            }.value
            if ok {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await refreshLibrary(force: true)
            }
            return (ok, ok ? nil : "catalog_failed")
        case "music_next":
            let ok = await Task.detached {
                self.music.performCatalogAction(url: meta.url, trackName: meta.n, action: .playNext)
            }.value
            return (ok, ok ? nil : "catalog_failed")
        default:
            return (false, "unsupported")
        }
    }

    private func loadDemoLibrary() {
        let now = Date().timeIntervalSince1970
        let demoTracks: [TrackMeta] = [
            TrackMeta(i: "DEMO0001", n: "Glass Horizons", a: "Nora Vance", al: "Refraction", aa: "Nora Vance", d: 234, tn: 1, dn: 1, y: 2026, g: "Electronic", da: now - 3600),
            TrackMeta(i: "DEMO0002", n: "Velvet Static", a: "Nora Vance", al: "Refraction", aa: "Nora Vance", d: 198, tn: 2, dn: 1, y: 2026, g: "Electronic", da: now - 3600),
            TrackMeta(i: "DEMO0003", n: "Midnight Tape", a: "Kaito Trio", al: "Blue Room Sessions", aa: "Kaito Trio", d: 281, tn: 1, dn: 1, y: 2025, g: "Jazz", da: now - 86400),
            TrackMeta(i: "DEMO0004", n: "Rain on 5th", a: "Kaito Trio", al: "Blue Room Sessions", aa: "Kaito Trio", d: 245, tn: 2, dn: 1, y: 2025, g: "Jazz", da: now - 86400),
            TrackMeta(i: "DEMO0005", n: "Solstice", a: "The Pinewood Collective", al: "Cedar & String", aa: "The Pinewood Collective", d: 212, tn: 1, dn: 1, y: 2025, g: "Indie", da: now - 172800),
            TrackMeta(i: "DEMO0006", n: "Copper Wire", a: "The Pinewood Collective", al: "Cedar & String", aa: "The Pinewood Collective", d: 189, tn: 2, dn: 1, y: 2025, g: "Indie", da: now - 172800),
            TrackMeta(i: "DEMO0007", n: "Nocturne in Glass", a: "Elena Solis", al: "Quiet Hours", aa: "Elena Solis", d: 268, tn: 1, dn: 1, y: 2024, g: "Classical", da: now - 259200),
            TrackMeta(i: "DEMO0008", n: "Warm Analog", a: "Solaris FM", al: "Late Broadcast", aa: "Solaris FM", d: 204, tn: 1, dn: 1, y: 2026, g: "Ambient", da: now - 345600),
        ]
        var map: [String: TrackMeta] = [:]
        var order: [String] = []
        for t in demoTracks {
            let k = "library|\(t.i)"
            map[k] = t
            order.append(k)
        }
        let pl1 = PlaylistMeta(i: "DEMOPL01", n: "Evening Focus", t: ["DEMO0001", "DEMO0003", "DEMO0007", "DEMO0008"])
        let pl2 = PlaylistMeta(i: "DEMOPL02", n: "Favorite Songs", t: ["DEMO0001", "DEMO0005", "DEMO0003"], s: true)
        for pl in [pl1, pl2] {
            for tid in pl.t {
                if let m = map["library|\(tid)"] { map["\(pl.i)|\(tid)"] = m }
            }
        }
        tracks = map
        libraryOrder = order
        playlists = [pl1, pl2]
        libraryCount = order.count
        if let data = try? JSONEncoder().encode(LibraryPayload(tracks: map, library: order, playlists: playlists)),
           let s = String(data: data, encoding: .utf8) {
            cachedLibraryJSON = s
        }
        let first = demoTracks[0]
        snapshot = PlayerSnapshot(
            connected: true,
            state: .playing,
            position: 84,
            volume: 68,
            mute: false,
            shuffle: false,
            repeat: .off,
            track: Track(id: first.i, playlistID: "library", name: first.n, artist: first.a,
                         album: first.al, albumArtist: first.aa, genre: first.g,
                         duration: first.d, trackNumber: first.tn, discNumber: first.dn, favorited: true),
            eqEnabled: true
        )
        eqEnabledKnown = true
        eq = EQState(enabled: true, preamp: -5.0, bands: [5.0, 4.0, 1.5, -1.0, -2.0, 0.0, 1.5, 3.0, 4.0, 3.0],
                     preset: "electronic-house", profileName: "Electronic & House",
                     autoEQ: true, autoReason: "Matched genre 'Electronic'")
        queue = PlayQueue(label: "Evening Focus", ids: pl1.t.map { "DEMOPL01|\($0)" }, index: 0, active: true)
        musicRunning = true
        automationDenied = false
        accessibilityOK = true
    }

    nonisolated private static func demoArtwork(trackID: String, maxDim: Int) -> Data? {
        let palettes: [String: (NSColor, NSColor, NSColor)] = [
            "DEMO0001": (NSColor(red: 0.96, green: 0.25, blue: 0.36, alpha: 1), NSColor(red: 0.38, green: 0.18, blue: 0.72, alpha: 1), NSColor(red: 0.08, green: 0.07, blue: 0.14, alpha: 1)),
            "DEMO0002": (NSColor(red: 0.96, green: 0.25, blue: 0.36, alpha: 1), NSColor(red: 0.38, green: 0.18, blue: 0.72, alpha: 1), NSColor(red: 0.08, green: 0.07, blue: 0.14, alpha: 1)),
            "DEMO0003": (NSColor(red: 0.12, green: 0.45, blue: 0.85, alpha: 1), NSColor(red: 0.08, green: 0.72, blue: 0.75, alpha: 1), NSColor(red: 0.05, green: 0.10, blue: 0.18, alpha: 1)),
            "DEMO0004": (NSColor(red: 0.12, green: 0.45, blue: 0.85, alpha: 1), NSColor(red: 0.08, green: 0.72, blue: 0.75, alpha: 1), NSColor(red: 0.05, green: 0.10, blue: 0.18, alpha: 1)),
            "DEMO0005": (NSColor(red: 0.94, green: 0.56, blue: 0.18, alpha: 1), NSColor(red: 0.78, green: 0.28, blue: 0.32, alpha: 1), NSColor(red: 0.16, green: 0.09, blue: 0.07, alpha: 1)),
            "DEMO0006": (NSColor(red: 0.94, green: 0.56, blue: 0.18, alpha: 1), NSColor(red: 0.78, green: 0.28, blue: 0.32, alpha: 1), NSColor(red: 0.16, green: 0.09, blue: 0.07, alpha: 1)),
            "DEMO0007": (NSColor(red: 0.52, green: 0.44, blue: 0.88, alpha: 1), NSColor(red: 0.20, green: 0.22, blue: 0.38, alpha: 1), NSColor(red: 0.07, green: 0.07, blue: 0.12, alpha: 1)),
            "DEMO0008": (NSColor(red: 0.16, green: 0.72, blue: 0.54, alpha: 1), NSColor(red: 0.12, green: 0.38, blue: 0.56, alpha: 1), NSColor(red: 0.05, green: 0.11, blue: 0.12, alpha: 1)),
        ]
        let (c1, c2, bg) = palettes[trackID] ?? (NSColor.systemPink, NSColor.systemIndigo, NSColor.black)
        let s = CGFloat(max(96, min(600, maxDim)))
        let img = NSImage(size: NSSize(width: s, height: s), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let grad = CGGradient(colorsSpace: cs, colors: [bg.cgColor, c2.cgColor, c1.cgColor] as CFArray, locations: [0, 0.55, 1])!
            ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: s, y: s), options: [])
            ctx.setFillColor(c1.withAlphaComponent(0.35).cgColor)
            ctx.fillEllipse(in: CGRect(x: s * 0.18, y: s * 0.22, width: s * 0.64, height: s * 0.64))
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.45).cgColor)
            ctx.setLineWidth(max(1.5, s * 0.012))
            ctx.strokeEllipse(in: CGRect(x: s * 0.24, y: s * 0.28, width: s * 0.52, height: s * 0.52))
            return true
        }
        guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }

    // MARK: - Keys

    nonisolated(unsafe) private var libraryPID = ""

    nonisolated func normPlaylist(_ p: String) -> String {
        (!libraryPID.isEmpty && p == libraryPID) ? "library" : p
    }

    nonisolated func splitKey(_ key: String) -> (String, String) {
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        return (parts.first ?? "library", parts.count > 1 ? parts[1] : key)
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

actor AsyncSemaphore {
    private var permits: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.permits = limit }

    func acquire() async {
        if permits > 0 {
            permits -= 1
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func release() {
        if let first = waiters.first {
            waiters.removeFirst()
            first.resume()
        } else {
            permits += 1
        }
    }
}
