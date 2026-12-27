import Foundation
import AppKit
import ImageIO
import UniformTypeIdentifiers
import FlyingFox
import SonorisCore
import zlib

// MARK: - Gzip & Stable Hashing

enum Gzip {
    static func compressBest(_ data: Data) -> Data? { compress(data, level: Z_BEST_COMPRESSION) }
    static func compress(_ data: Data, level: Int32 = Z_DEFAULT_COMPRESSION) -> Data? {
        guard !data.isEmpty else { return Data() }
        var stream = z_stream()
        guard deflateInit2_(&stream, level, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { deflateEnd(&stream) }
        var out = Data(count: max(128, data.count / 2))
        let status: Int32 = data.withUnsafeBytes { src in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: src.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(data.count)
            while true {
                let written = Int(stream.total_out)
                if written >= out.count { out.count += max(1024, data.count / 4) }
                let rc = out.withUnsafeMutableBytes { dst -> Int32 in
                    let base = dst.bindMemory(to: Bytef.self).baseAddress!
                    stream.next_out = base.advanced(by: written)
                    stream.avail_out = uInt(dst.count - written)
                    return deflate(&stream, Z_FINISH)
                }
                if rc == Z_STREAM_END { return rc }
                if rc != Z_OK { return rc }
            }
        }
        guard status == Z_STREAM_END else { return nil }
        out.count = Int(stream.total_out)
        return out
    }

    static func fnv1aHex(_ s: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h ^= UInt64(b); h &*= 0x100000001b3 }
        return String(format: "%016llx", h)
    }
}

final class AuthCache: @unchecked Sendable {
    static let shared = AuthCache()
    private let lock = NSLock()
    private var key = ""
    private var revoked: Set<String> = []
    private var demo = false
    func set(key: String? = nil, revoked: Set<String>? = nil, demo: Bool? = nil) {
        lock.lock(); if let key { self.key = key }; if let revoked { self.revoked = revoked }; if let demo { self.demo = demo }; lock.unlock()
    }
    func isAuthorized(key reqKey: String?, deviceID: String?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !key.isEmpty, reqKey == key else { return false }
        if let id = deviceID, !id.isEmpty, revoked.contains(id) { return false }
        return true
    }
    func isRevoked(_ deviceID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !deviceID.isEmpty && revoked.contains(deviceID)
    }
    var isDemo: Bool { lock.lock(); defer { lock.unlock() }; return demo }
}

/// Thread-safe monotonic generation counter so stale multi-track AX loops abort immediately
/// whenever a newer Play / Play Next / Clear / Restore command arrives.
final class QueueOpCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var gen: UInt64 = 0
    @discardableResult func bump() -> UInt64 { lock.lock(); defer { lock.unlock() }; gen &+= 1; return gen }
    func isCurrent(_ g: UInt64) -> Bool { lock.lock(); defer { lock.unlock() }; return gen == g }
}

// MARK: - Models

struct NetworkEndpoint: Identifiable, Equatable, Sendable {
    let id: String; let kind: String; let label: String; let detail: String; let url: String
}

struct DeviceRecord: Identifiable, Codable, Equatable, Sendable {
    var id, name, platform, browser: String
    var pwa: Bool
    var ip, transport: String
    var firstSeen, lastSeen: Double
    var online, revoked: Bool
}

struct PlayQueue: Codable, Sendable, Equatable {
    var label: String
    var ids: [String]
    var cids: [String] = []
    var index: Int
    var active: Bool
}

actor WSHub {
    private var clients: [UUID: (deviceID: String?, cont: AsyncStream<WSMessage>.Continuation)] = [:]
    var count: Int { clients.count }
    var activeDeviceIDs: Set<String> { Set(clients.values.compactMap(\.deviceID)) }
    func add(_ id: UUID, deviceID: String?, _ c: AsyncStream<WSMessage>.Continuation) { clients[id] = (deviceID, c) }
    @discardableResult func remove(_ id: UUID) -> String? { clients.removeValue(forKey: id)?.deviceID }
    func disconnectDevice(_ deviceID: String) {
        for (id, e) in clients where e.deviceID == deviceID {
            e.cont.yield(.text("{\"t\":\"revoked\"}"))
            e.cont.finish()
            clients.removeValue(forKey: id)
        }
    }
    func broadcast(_ text: String) { for e in clients.values { e.cont.yield(.text(text)) } }
}

@MainActor
final class RelayCore: ObservableObject {
    @Published var snapshot = PlayerSnapshot(connected: false, state: .stopped, position: 0, volume: 50, mute: false, shuffle: false, repeat: .off, track: nil, eqEnabled: false)
    @Published var eq = EQState(enabled: false, preamp: -2.5, bands: [2,2.5,1.5,0,-0.5,0,1,2,1.5,0.5], preset: "harman-warmth", profileName: "Harman Balanced", autoEQ: true, autoReason: "Matches EQ to genre & metadata")
    @Published var currentArtwork: NSImage?
    @Published var clientCount = 0
    @Published var musicRunning = false
    @Published var automationOK = false
    @Published var automationDenied = false
    @Published var accessibilityOK = false
    @Published var streamPermissionOK: Bool = AudioStreamer.hasPermission()
    @Published var libraryCount = 0
    @Published var playlistCount = 0
    @Published var endpoints: [NetworkEndpoint] = []
    @Published var activeURL = "http://127.0.0.1:7777"
    @Published var pairingCode = ""
    @Published var selectedKind: String = UserDefaults.standard.string(forKey: "sonorisEndpointKind") ?? "auto" {
        didSet { UserDefaults.standard.set(selectedKind, forKey: "sonorisEndpointKind"); updateActiveURL() }
    }
    @Published var devices: [DeviceRecord] = []
    @Published var accentHex: String = UserDefaults.standard.string(forKey: "sonorisAccentHex") ?? "#E83B4A"
    @Published var themeMode: String = UserDefaults.standard.string(forKey: "sonorisThemeMode") ?? "system"
    @Published var activeStreamSummary = ""

    func refreshPermissions() {
        streamPermissionOK = AudioStreamer.hasPermission() || isDemoMode
        accessibilityOK = isDemoMode || music.isAccessibilityTrusted(prompt: false)
    }

    func setTheme(theme: String?, accent: String?) {
        if let t = theme, ["system", "light", "dark"].contains(t), t != themeMode {
            themeMode = t
            UserDefaults.standard.set(t, forKey: "sonorisThemeMode")
        }
        if let a = accent, a.hasPrefix("#"), a.count == 7, a.uppercased() != accentHex {
            accentHex = a.uppercased()
            UserDefaults.standard.set(accentHex, forKey: "sonorisAccentHex")
        }
    }

    let hub = WSHub()
    let server = RelayServer()
    nonisolated let music = MusicController.shared

    var accessKey: String {
        if let k = UserDefaults.standard.string(forKey: "sonorisKey"), !k.isEmpty { return k }
        let k = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(k, forKey: "sonorisKey")
        return k
    }

    var eqAutoEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "sonorisAutoEQ") == nil ? true : UserDefaults.standard.bool(forKey: "sonorisAutoEQ") }
        set { UserDefaults.standard.set(newValue, forKey: "sonorisAutoEQ") }
    }
    var eqFallbackID: String {
        get { UserDefaults.standard.string(forKey: "sonorisEQFallback") ?? "harman-warmth" }
        set { UserDefaults.standard.set(newValue, forKey: "sonorisEQFallback") }
    }
    var eqActiveProfileID: String {
        get { UserDefaults.standard.string(forKey: "sonorisEQProfile") ?? "harman-warmth" }
        set { UserDefaults.standard.set(newValue, forKey: "sonorisEQProfile") }
    }
    var eqOutputTarget: EQOutputTarget {
        get { EQOutputTarget(rawValue: UserDefaults.standard.string(forKey: "sonorisEQOutputTarget") ?? "auto") ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "sonorisEQOutputTarget") }
    }
    var deviceEQTargets: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: "sonorisDeviceEQTargets") as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "sonorisDeviceEQTargets") }
    }
    func eqTarget(forDeviceID id: String) -> EQOutputTarget {
        if let raw = deviceEQTargets[id], let t = EQOutputTarget(rawValue: raw), t != .auto { return t }
        return .airpods
    }
    var autoMixMode: String {
        get { UserDefaults.standard.string(forKey: "sonorisAutoMixMode") ?? "off" }
        set { UserDefaults.standard.set(newValue, forKey: "sonorisAutoMixMode") }
    }
    var crossfadeSec: Int {
        get { let v = UserDefaults.standard.integer(forKey: "sonorisCrossfadeSec"); return (2...12).contains(v) ? v : 6 }
        set { UserDefaults.standard.set(max(2, min(12, newValue)), forKey: "sonorisCrossfadeSec") }
    }

    var isDemoMode: Bool { CommandLine.arguments.contains("--demo") || ProcessInfo.processInfo.environment["SONORIS_DEMO"] == "1" }

    private var revokedIDs: Set<String> = []
    private var tracks: [String: TrackMeta] = [:]
    private var trackByTitleArtist: [String: String] = [:]
    private var trackByTitle: [String: [String]] = [:]
    private var libOrder: [String] = []
    private var playlists: [PlaylistMeta] = []
    private var catalogMeta: [String: CatalogMeta] = [:]
    private var activePreview: CatalogMeta?
    private var queue: PlayQueue?
    private var queueContextLabel = ""
    private var posTimestampMs: Double = 0
    private var playbackRate: Double = 0
    private var currentStoreID = ""
    private var qVer: UInt64 = 1
    private var libVer = "0"
    private var queueSyncTask: Task<Void, Never>?
    private var lastQueuePollAt = Date.distantPast
    private var cachedLibRaw = Data("{\"v\":2,\"s\":[],\"t\":[],\"l\":[],\"p\":[],\"ver\":\"0\"}".utf8)
    private var cachedLibGzip: Data?
    private var currentLyricsTrackID = ""
    private var currentLyricsJSON = "{\"trackId\":\"\",\"sync\":\"none\",\"source\":\"none\",\"lines\":[]}"
    private var lyricsTask: Task<Void, Never>?
    private var cachedAirPlay = "[]"
    private var cachedAirPlayAt = Date.distantPast
    private var cachedProfilesObj: [[String: Any]] = EQCatalog.profiles.map { ["id":$0.id,"name":$0.name,"category":$0.category,"description":$0.description,"tags":$0.tags,"preamp":$0.preamp,"bands":$0.bands] }
    private var searchCache: [String: (at: Date, json: String)] = [:]
    private var genreCache: [String: String] = [:]
    private var negArtKeys: Set<String> = []
    private let artCache = NSCache<NSString, NSData>()
    private let artDir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Sonoris/art", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private var pollTask: Task<Void, Never>?
    private var pollWake: CheckedContinuation<Void, Never>?
    private var pollGen: UInt64 = 0
    private var pollNeedsImmediate = false
    private var saveDevicesTask: Task<Void, Never>?
    private var fadeResetTask: Task<Void, Never>?
    private var bonjour: NetService?
    private var distObs: NSObjectProtocol?
    private var pairingExpiresAt = Date.distantFuture
    private var lastPushWake = Date.distantPast
    private var lastNetRefresh = Date.distantPast
    private var lastArtworkID = "", lastAutoEQTrackID = "", eqManualOverrideID = ""
    private var lastBroadcastTrackID = ""
    private var lastBroadcastState: PlayState = .stopped
    private var lastBroadcastQVer: UInt64 = 0
    private var seekGrace = Date.distantPast, volGrace = Date.distantPast, stateGrace = Date.distantPast, trackGrace = Date.distantPast, shuffleGrace = Date.distantPast, favGrace = Date.distantPast
    private let queueOp = QueueOpCounter()
    private var optPos = 0.0, optVol = 50
    private var optState: PlayState = .stopped
    private var optShuffle = false
    private var optTrack: Track?
    private var eqPrimed = false
    private var needsFullPoll = true
    private var musicWasRunning = false
    private var libWatchSource: DispatchSourceFileSystemObject?
    private var libWatchFD: Int32 = -1
    private var libWatchDebounce: Task<Void, Never>?
    private var libRebuildTask: Task<Void, Never>?

    func start() {
        loadDevices()
        AuthCache.shared.set(key: accessKey, revoked: revokedIDs, demo: isDemoMode)
        rotatePairingCode()
        refreshNetworkEndpoints()
        startBonjour()
        artCache.countLimit = 180

        AudioStreamer.shared.onClientCountChanged = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeStreamSummary = AudioStreamer.shared.activeCodecLabel
                if self.eqOutputTarget == .auto {
                    if let t = self.snapshot.track, self.eqAutoEnabled, t.id != self.eqManualOverrideID {
                        await self.runSmartAutoEQ(for: t)
                    } else if self.eq.enabled && self.eq.preset != "custom" {
                        await self.applyEQ(profileID: self.eq.preset)
                    }
                    let eqMsg = "{\"t\":\"eq\",\"eq\":\(self.eqJSON(includeProfiles: false))}"
                    await self.hub.broadcast(eqMsg)
                }
            }
        }
        if isDemoMode {
            streamPermissionOK = true
            loadDemoLibrary()
            Task { await server.start(core: self) }
            return
        }

        distObs = DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.Music.playerInfo"), object: nil, queue: .main) { [weak self] note in
            let info = note.userInfo
            Task { @MainActor [weak self] in
                self?.handlePlayerInfoNotification(info)
            }
        }
        startLibraryWatcher()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                let delay = await self.tick()
                if self.pollNeedsImmediate { self.pollNeedsImmediate = false; continue }
                await self.sleepPoll(seconds: delay)
            }
        }
        Task { await server.start(core: self) }
        Task { [weak self] in
            Task.detached(priority: .utility) { MusicController.shared.cleanupLegacyQueuePlaylist() }
            await self?.refreshAirPlayCache()
            await self?.refreshEQ()
            await self?.refreshLibrary(force: true)
            let ok = await Task.detached(operation: { self?.music.probeAutomation() ?? false }).value
            self?.automationOK = ok
        }
    }

    func rotatePairingCode() {
        pairingCode = String(format: "%06d", Int.random(in: 100_000...999_999))
        pairingExpiresAt = Date.distantFuture
    }

    func markPairingUsed() {
        let grace = Date().addingTimeInterval(120)
        if pairingExpiresAt == .distantFuture || grace < pairingExpiresAt { pairingExpiresAt = grace }
    }

    func verifyPairingCode(_ code: String) -> Bool {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pairingCode.isEmpty, trimmed == pairingCode, Date() <= pairingExpiresAt else { return false }
        markPairingUsed()
        return true
    }

    func rotateAccessKey() {
        let k = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(k, forKey: "sonorisKey")
        revokedIDs.removeAll(); saveRevoked()
        AuthCache.shared.set(key: k, revoked: revokedIDs)
        refreshNetworkEndpoints()
    }

    // MARK: - Networking (Zero-Subprocess Discovery)

    private func startBonjour() {
        let svc = NetService(domain: "local.", type: "_sonoris._tcp.", name: "Sonoris on \(Host.current().localizedName ?? "Mac")", port: 7777)
        svc.publish(); bonjour = svc
    }

    func refreshNetworkEndpoints() {
        let key = accessKey
        endpoints = Self.discoverEndpoints(key: key)
        updateActiveURL()
    }

    private func updateActiveURL() {
        if selectedKind != "auto", let m = endpoints.first(where: { $0.kind == selectedKind }) { activeURL = m.url; return }
        for k in ["wifi", "tailscale", "bonjour", "localhost"] {
            if let m = endpoints.first(where: { $0.kind == k }) { activeURL = m.url; return }
        }
        activeURL = "http://127.0.0.1:7777/?key=\(accessKey)"
    }

    nonisolated static func discoverEndpoints(key: String) -> [NetworkEndpoint] {
        var eps: [NetworkEndpoint] = []
        var wifiIP: String?, tsIP: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            defer { freeifaddrs(ifaddr) }
            var cur: UnsafeMutablePointer<ifaddrs>? = first
            while let p = cur {
                defer { cur = p.pointee.ifa_next }
                guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
                let name = String(cString: p.pointee.ifa_name)
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                let ip = String(cString: host)
                if name.hasPrefix("en") && !ip.hasPrefix("169.254.") && wifiIP == nil { wifiIP = ip }
                if name.hasPrefix("utun") && ip.hasPrefix("100.") && tsIP == nil { tsIP = ip }
            }
        }
        if let w = wifiIP { eps.append(.init(id: "wifi", kind: "wifi", label: "Same Wi-Fi", detail: w, url: "http://\(w):7777/?key=\(key)")) }
        let rawHost = ProcessInfo.processInfo.hostName
        let cleanHost = rawHost.hasSuffix(".local") ? rawHost : "\(rawHost).local"
        eps.append(.init(id: "bonjour", kind: "bonjour", label: "Bonjour (.local)", detail: cleanHost, url: "http://\(cleanHost):7777/?key=\(key)"))
        if let t = tsIP { eps.append(.init(id: "tailscale", kind: "tailscale", label: "Tailscale", detail: t, url: "http://\(t):7777/?key=\(key)")) }
        eps.append(.init(id: "localhost", kind: "localhost", label: "This Mac", detail: "127.0.0.1", url: "http://127.0.0.1:7777/?key=\(key)"))
        return eps
    }

    // MARK: - Devices Registry (Debounced Disk Persistence)

    private func loadDevices() {
        revokedIDs = Set(UserDefaults.standard.stringArray(forKey: "sonoris.revokedDeviceIDs") ?? [])
        if let data = UserDefaults.standard.data(forKey: "sonoris.devices"),
           let list = try? JSONDecoder().decode([DeviceRecord].self, from: data) {
            devices = list.filter { !$0.revoked && !revokedIDs.contains($0.id) }
        }
    }
    private func saveDevicesNow() {
        saveDevicesTask?.cancel()
        if let d = try? JSONEncoder().encode(devices) { UserDefaults.standard.set(d, forKey: "sonoris.devices") }
    }
    private func scheduleSaveDevices() {
        saveDevicesTask?.cancel()
        saveDevicesTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            guard !Task.isCancelled else { return }
            self?.saveDevicesNow()
        }
    }
    private func saveRevoked() {
        UserDefaults.standard.set(Array(revokedIDs), forKey: "sonoris.revokedDeviceIDs")
        AuthCache.shared.set(revoked: revokedIDs)
    }
    func unrevokeDevice(_ id: String) { if revokedIDs.remove(id) != nil { saveRevoked() } }

    func touchDevice(id: String?, name: String?, userAgent: String?, ip: String?, pwa: Bool?, online: Bool? = nil) {
        guard let id, !id.isEmpty, !revokedIDs.contains(id) else { return }
        let now = Date().timeIntervalSince1970
        let ipStr = (ip ?? "127.0.0.1").replacingOccurrences(of: "::ffff:", with: "")
        let tr = (ipStr == "127.0.0.1" || ipStr == "::1") ? "Localhost" : (ipStr.hasPrefix("100.") ? "Tailscale" : "Wi-Fi")
        if let idx = devices.firstIndex(where: { $0.id == id }) {
            if let name, !name.isEmpty { devices[idx].name = name }
            if !ipStr.isEmpty { devices[idx].ip = ipStr; devices[idx].transport = tr }
            if let pwa { devices[idx].pwa = pwa }
            if let online { devices[idx].online = online }
            devices[idx].lastSeen = now
        } else {
            let p = Self.parseUA(userAgent ?? "")
            let isPWA = pwa ?? false
            let defName = (name?.isEmpty == false ? name! : nil) ?? (isPWA ? "\(p.0) PWA" : "\(p.0) · \(p.1)")
            // Reuse matching offline non-PWA localhost entry to avoid duplicate browser rows
            if !isPWA && tr == "Localhost",
               let dup = devices.firstIndex(where: { !$0.online && !$0.pwa && $0.transport == "Localhost" && $0.platform == p.0 && $0.browser == p.1 && $0.name == defName }) {
                devices[dup].id = id
                devices[dup].ip = ipStr
                devices[dup].lastSeen = now
                if let online { devices[dup].online = online }
            } else {
                devices.insert(.init(id: id, name: defName, platform: p.0, browser: p.1, pwa: isPWA, ip: ipStr, transport: tr, firstSeen: now, lastSeen: now, online: online ?? false, revoked: false), at: 0)
            }
            // Cap offline anonymous localhost rows at 2
            var seenLocal = 0
            devices.removeAll { d in
                guard !d.online && !d.pwa && d.transport == "Localhost" else { return false }
                seenLocal += 1; return seenLocal > 2
            }
        }
        scheduleSaveDevices()
    }

    func syncOnlineDevices(_ activeIDs: Set<String>) {
        var changed = false
        for i in devices.indices {
            let on = activeIDs.contains(devices[i].id) && !devices[i].revoked
            if devices[i].online != on { devices[i].online = on; changed = true }
        }
        if changed { scheduleSaveDevices() }
    }
    func renameDevice(id: String, name: String) {
        guard let i = devices.firstIndex(where: { $0.id == id }) else { return }
        devices[i].name = name.trimmingCharacters(in: .whitespacesAndNewlines); saveDevicesNow()
    }
    func removeDevice(id: String) {
        guard !id.isEmpty else { return }
        saveDevicesTask?.cancel()
        revokedIDs.insert(id); saveRevoked()
        devices.removeAll { $0.id == id }; saveDevicesNow()
        Task {
            await hub.disconnectDevice(id)
            let online = await hub.activeDeviceIDs
            await MainActor.run {
                self.syncOnlineDevices(online)
                self.clientCount = online.count
            }
            await hub.broadcast("{\"t\":\"devices\"}")
        }
    }
    func devicesJSON() -> String { (try? JSONEncoder().encode(devices)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]" }

    nonisolated private static func parseUA(_ ua: String) -> (String, String) {
        let l = ua.lowercased()
        let pl = l.contains("iphone") ? "iPhone" : l.contains("ipad") ? "iPad" : (l.contains("macintosh") || l.contains("mac os")) ? "Mac" : l.contains("android") ? "Android" : "Web"
        let br = (l.contains("crios") || l.contains("chrome")) ? "Chrome" : (l.contains("fxios") || l.contains("firefox")) ? "Firefox" : l.contains("edg") ? "Edge" : l.contains("safari") ? "Safari" : "Browser"
        return (pl, br)
    }

    // MARK: - AirPlay (Cached)

    func refreshAirPlayCache() async {
        let list: [AirPlayDeviceInfo] = isDemoMode ? [
            .init(name: "M2 MacBook Air", kind: "Built-in Speaker", selected: true, available: true, volume: 68, source: "system"),
            .init(name: "Living Room HomePod", kind: "HomePod", selected: false, available: true, volume: 55, source: "airplay"),
            .init(name: "Studio AirPods Pro", kind: "Bluetooth", selected: false, available: true, volume: 40, source: "system")
        ] : await Task.detached { self.music.airPlayDevices() }.value
        cachedAirPlay = (try? JSONEncoder().encode(list)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        cachedAirPlayAt = Date()
    }

    func airPlayJSON() -> String {
        if Date().timeIntervalSince(cachedAirPlayAt) > 15 { Task { await refreshAirPlayCache() } }
        return cachedAirPlay
    }

    func setAirPlay(name: String, selected: Bool?, volume: Int?, exclusive: Bool) async -> String {
        if !isDemoMode {
            Task.detached { [music] in
                if let selected { try? music.setAirPlayDevice(name: name, selected: selected, exclusive: exclusive) }
                if let volume { try? music.setAirPlayVolume(name: name, volume: volume) }
            }
        }
        // Optimistic cache update for < 10ms response
        if let selected, let data = cachedAirPlay.data(using: .utf8),
           var arr = try? JSONDecoder().decode([AirPlayDeviceInfo].self, from: data) {
            for i in arr.indices {
                if arr[i].name == name { arr[i].selected = selected }
                else if exclusive && selected { arr[i].selected = false }
            }
            if let enc = try? JSONEncoder().encode(arr), let s = String(data: enc, encoding: .utf8) { cachedAirPlay = s }
        }
        if eqOutputTarget == .auto && eq.enabled {
            await applyEQ(profileID: eqActiveProfileID)
        }
        Task { try? await Task.sleep(nanoseconds: 500_000_000); await self.refreshAirPlayCache() }
        return cachedAirPlay
    }

    // MARK: - Poll Tick & SIL-Safe Grace Windows

    private func applyGraceWindows(_ snap: inout PlayerSnapshot) {
        let now = Date()
        if now < seekGrace { snap.position = optPos }
        if now < volGrace { snap.volume = optVol }
        if now < stateGrace { snap.state = optState }
        if now < shuffleGrace { snap.shuffle = optShuffle }
        if now < trackGrace, let opt = optTrack {
            let matched: Bool
            if let cur = snap.track { matched = (cur.id == opt.id || cur.name == opt.name) } else { matched = false }
            if matched { trackGrace = .distantPast; optTrack = nil }
            else {
                snap.track = opt
                snap.state = .playing
                if snap.position <= 0 { snap.position = optPos }
            }
        }
    }

    func wakePoll(full: Bool = false) {
        if full { needsFullPoll = true }
        pollGen &+= 1
        if let cont = pollWake { pollWake = nil; cont.resume() }
        else { pollNeedsImmediate = true }
    }

    /// Zero-latency (< 2 ms) push handler for macOS Music.app com.apple.Music.playerInfo notifications.
    private func handlePlayerInfoNotification(_ info: [AnyHashable: Any]?) {
        if let info {
            let psStr = (info["Player State"] as? String ?? "").lowercased()
            let newState: PlayState = psStr == "playing" ? .playing : (psStr == "paused" ? .paused : .stopped)
            let now = Date()
            if now >= stateGrace { snapshot.state = newState; playbackRate = newState == .playing ? 1.0 : 0.0 }
            if let pidNum = info["PersistentID"] as? NSNumber {
                let hexID = String(format: "%016llX", pidNum.uint64Value)
                if now >= trackGrace, snapshot.track?.id != hexID {
                    if let m = tracks[hexID] {
                        let pl = snapshot.track?.playlistID ?? "library"
                        snapshot.track = Track(id: hexID, playlistID: pl, name: m.n, artist: m.a, album: m.al, albumArtist: m.aa, genre: m.g, duration: m.d, trackNumber: m.tn, discNumber: m.dn, favorited: m.fav)
                        snapshot.position = 0; posTimestampMs = now.timeIntervalSince1970 * 1000.0
                        currentStoreID = m.sid
                    } else if let nm = info["Name"] as? String, !nm.isEmpty {
                        let durMs = (info["Total Time"] as? NSNumber)?.doubleValue ?? 0
                        snapshot.track = Track(id: hexID, playlistID: "library", name: nm,
                                               artist: info["Artist"] as? String ?? "",
                                               album: info["Album"] as? String ?? "",
                                               albumArtist: info["Album Artist"] as? String ?? "",
                                               genre: info["Genre"] as? String ?? "",
                                               duration: durMs / 1000.0,
                                               trackNumber: (info["Track Number"] as? NSNumber)?.intValue ?? 0,
                                               discNumber: (info["Disc Number"] as? NSNumber)?.intValue ?? 0,
                                               favorited: tracks[hexID]?.fav ?? false)
                        snapshot.position = 0; posTimestampMs = now.timeIntervalSince1970 * 1000.0
                    }
                    pushState(force: true, includeQueue: false)
                    scheduleQueueSync(ensureOpen: false, delaysMs: [180, 650])
                } else {
                    pushState(force: true, includeQueue: false)
                }
            } else {
                pushState(force: true, includeQueue: false)
            }
        }
        guard Date().timeIntervalSince(lastPushWake) >= 0.08 else { return }
        lastPushWake = Date()
        wakePoll(full: true)
    }

    private func rebuildTrackMatchIndex() {
        var byTA: [String: String] = [:]
        var byT: [String: [String]] = [:]
        byTA.reserveCapacity(tracks.count)
        byT.reserveCapacity(tracks.count)
        for (id, m) in tracks {
            let nt = m.n.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let na = m.a.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !nt.isEmpty {
                byTA["\(nt)|\(na)"] = id
                byT[nt, default: []].append(id)
            }
        }
        trackByTitleArtist = byTA
        trackByTitle = byT
    }

    private func matchLibraryTrack(title: String, artist: String) -> String? {
        let nt = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let na = artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = trackByTitleArtist["\(nt)|\(na)"] { return exact }
        if let candidates = trackByTitle[nt] {
            if candidates.count == 1 { return candidates[0] }
            if let hit = candidates.first(where: { id in
                guard let a = tracks[id]?.a.lowercased() else { return false }
                return !na.isEmpty && (a.contains(na) || na.contains(a))
            }) { return hit }
            return candidates.first
        }
        return nil
    }

    /// Reads Music.app's real `Continue Playing` queue via sanctioned Accessibility and broadcasts 1:1 parity.
    func syncQueueFromMusic(ensureOpen: Bool = false) async {
        guard !isDemoMode, music.isRunning() else { return }
        let native = await Task.detached { self.music.readContinuePlayingQueue(ensureOpen: ensureOpen) }.value
        lastQueuePollAt = Date()
        guard let native else { return }

        if let mixOn = native.autoMixOn {
            if mixOn && autoMixMode == "off" { autoMixMode = "automix" }
            else if !mixOn && autoMixMode == "automix" { autoMixMode = "off" }
        }

        let curTrack = snapshot.track
        let curKey = curTrack.map { "\($0.playlistID.isEmpty ? "library" : $0.playlistID)|\($0.id)" } ?? ""
        var ids: [String] = []
        var cids: [String] = []
        if !curKey.isEmpty {
            ids.append(curKey)
            cids.append("cur")
        }
        for (idx, row) in native.rows.enumerated() {
            if let tid = matchLibraryTrack(title: row.title, artist: row.artist) {
                ids.append("library|\(tid)")
                cids.append("ax:\(idx)")
            } else {
                let ck = "cat|ax-\(Gzip.fnv1aHex(row.title.lowercased() + "|" + row.artist.lowercased()))"
                if catalogMeta[ck] == nil {
                    catalogMeta[ck] = CatalogMeta(id: ck, n: row.title, a: row.artist, al: "", d: 0, art: "", url: "", genre: nil, preview: nil)
                }
                ids.append(ck)
                cids.append("ax:\(idx)")
            }
        }
        let label = !native.sourceLabel.isEmpty ? native.sourceLabel : (!queueContextLabel.isEmpty ? queueContextLabel : (curTrack?.album ?? ""))
        let newQueue: PlayQueue? = ids.isEmpty ? nil : PlayQueue(label: label, ids: ids, cids: cids, index: 0, active: true)
        if newQueue != queue {
            queue = newQueue
            qVer &+= 1
            pushState(force: true, includeQueue: true)
        }
    }

    private func scheduleQueueSync(ensureOpen: Bool = false, delaysMs: [UInt64] = [280, 850]) {
        guard !isDemoMode else { return }
        queueSyncTask?.cancel()
        queueSyncTask = Task { [weak self] in
            var elapsed: UInt64 = 0
            for d in delaysMs {
                let wait = d > elapsed ? (d - elapsed) : 0
                elapsed = d
                if wait > 0 { try? await Task.sleep(nanoseconds: wait * 1_000_000) }
                if Task.isCancelled { return }
                await self?.syncQueueFromMusic(ensureOpen: ensureOpen)
            }
        }
    }

    /// Watches ~/Music/Music/Music Library.musiclibrary for live Mac-side library/favorite/playlist edits.
    private func startLibraryWatcher() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent("Music/Music/Music Library.musiclibrary/Library.musicdb"),
            home.appendingPathComponent("Music/Music/Music Library.musiclibrary")
        ]
        guard let target = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else { return }
        let fd = open(target.path, O_EVTONLY)
        guard fd >= 0 else { return }
        libWatchFD = fd
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .extend, .attrib], queue: .global(qos: .utility))
        src.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.libWatchDebounce?.cancel()
                self.libWatchDebounce = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 850_000_000)
                    guard !Task.isCancelled else { return }
                    await self?.refreshLibrary(force: true)
                }
            }
        }
        src.setCancelHandler { [fd] in close(fd) }
        libWatchSource = src
        src.resume()
    }

    private func sleepPoll(seconds: TimeInterval) async {
        pollGen &+= 1
        let myGen = pollGen
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            pollWake = cont
            let ns = UInt64(max(0.1, seconds) * 1_000_000_000)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: ns)
                guard let self, self.pollGen == myGen, let c = self.pollWake else { return }
                self.pollWake = nil
                c.resume()
            }
        }
    }

    private func tick() async -> TimeInterval {
        musicRunning = music.isRunning()
        musicWasRunning = musicRunning
        accessibilityOK = music.isAccessibilityTrusted(prompt: false)
        streamPermissionOK = AudioStreamer.hasPermission() || isDemoMode
        var snap: PlayerSnapshot
        var capturedPosTsMs = Date().timeIntervalSince1970 * 1000.0
        if !needsFullPoll && snapshot.connected && snapshot.track != nil && musicRunning {
            let f = await Task.detached { self.music.fastPoll() }.value
            if f.connected && f.state != .stopped && !f.trackID.isEmpty && f.trackID == snapshot.track?.id {
                snap = snapshot
                snap.connected = true; snap.state = f.state
                snap.position = f.position
                capturedPosTsMs = f.posTsMs
                snap.volume = f.volume; snap.mute = f.muted
            } else {
                let res = await Task.detached { self.music.poll() }.value
                snap = res.snapshot; capturedPosTsMs = res.posTsMs
                needsFullPoll = false
            }
        } else {
            let res = await Task.detached { self.music.poll() }.value
            snap = res.snapshot; capturedPosTsMs = res.posTsMs
            needsFullPoll = false
        }
        if !snap.connected && musicRunning { automationDenied = true; automationOK = false }
        if snap.connected { automationDenied = false; automationOK = true }
        let prevTrackID = snapshot.track?.id ?? ""
        let prevShuffle = snapshot.shuffle
        applyGraceWindows(&snap)
        if Date() >= seekGrace { posTimestampMs = capturedPosTsMs }
        playbackRate = snap.state == .playing ? 1.0 : 0.0
        if let tid = snap.track?.id, let sid = tracks[tid]?.sid, !sid.isEmpty { currentStoreID = sid }

        if let meta = activePreview, let cur = snap.track,
           cur.artist.isEmpty && (cur.name.hasSuffix(".m4a") || cur.name.contains("mzaf_")) {
            snap.track = Track(id: meta.id, playlistID: "cat", name: meta.n, artist: meta.a, album: meta.al, albumArtist: meta.a, genre: meta.genre ?? "", duration: cur.duration > 0 ? cur.duration : 30, trackNumber: 1, discNumber: 1, favorited: cur.favorited)
        } else if snap.state == .stopped && (queue?.active != true) {
            activePreview = nil
        }

        // Sync live favorite flips performed directly inside Music.app on the Mac
        if let cur = snap.track, let existing = tracks[cur.id], existing.fav != cur.favorited, Date() >= stateGrace, Date() >= favGrace {
            applyFavoriteDelta(trackID: cur.id, favorited: cur.favorited)
        }

        let nextDelay: TimeInterval = snap.state == .playing ? 2.0 : (clientCount > 0 ? 4.5 : (musicRunning ? 15.0 : 30.0))
        snapshot = snap
        if Date().timeIntervalSince(lastNetRefresh) > 20 { lastNetRefresh = Date(); refreshNetworkEndpoints() }
        let curID = snap.track?.id ?? ""
        if curID != lastArtworkID { lastArtworkID = curID; prefetchArtwork() }
        if let t = snap.track, t.id != currentLyricsTrackID { prefetchLyrics(for: t) }
        if let t = snap.track, t.id != lastAutoEQTrackID {
            lastAutoEQTrackID = t.id; eqManualOverrideID = ""
            if eqAutoEnabled { Task { [weak self] in await self?.runSmartAutoEQ(for: t) } }
        }
        // Keep queue 1:1 synced with Music.app whenever track/shuffle changes or every 6s when clients are connected.
        if musicRunning && (curID != prevTrackID || snap.shuffle != prevShuffle || (clientCount > 0 && Date().timeIntervalSince(lastQueuePollAt) > 6.0) || queue == nil) {
            Task { [weak self] in await self?.syncQueueFromMusic(ensureOpen: false) }
        }
        let online = await hub.activeDeviceIDs
        syncOnlineDevices(online); clientCount = await hub.count
        let qChanged = qVer != lastBroadcastQVer
        pushState(force: qChanged || curID != lastBroadcastTrackID || snap.state != lastBroadcastState, includeQueue: qChanged)
        return nextDelay
    }

    private func splitKey(_ k: String) -> (pl: String, id: String) {
        let parts = k.split(separator: "|", maxSplits: 1)
        return parts.count == 2 ? (String(parts[0]), String(parts[1])) : ("library", k)
    }

    private func trackFromKey(_ key: String) -> Track? {
        let (pl, id) = splitKey(key)
        if let m = tracks[id] {
            return Track(id: id, playlistID: pl, name: m.n, artist: m.a, album: m.al, albumArtist: m.aa, genre: m.g, duration: m.d, trackNumber: m.tn, discNumber: m.dn, favorited: m.fav)
        }
        if let c = catalogMeta[key] {
            return Track(id: c.id, playlistID: "cat", name: c.n, artist: c.a, album: c.al, albumArtist: c.a, genre: c.genre ?? "", duration: c.d, trackNumber: 1, discNumber: 1, favorited: false)
        }
        return nil
    }

    private func storeIDForKey(_ key: String, catalog: CatalogMeta? = nil) -> String? {
        if let cid = catalog?.id, !cid.isEmpty, cid.allSatisfy(\.isNumber) { return cid }
        let (_, id) = splitKey(key)
        if key.hasPrefix("cat|") {
            let candidate = catalogMeta[key]?.id ?? id
            return candidate.allSatisfy(\.isNumber) && !candidate.isEmpty ? candidate : nil
        }
        if let sid = tracks[id]?.sid, !sid.isEmpty { return sid }
        return nil
    }

    // MARK: - State, Library, EQ & Artwork Payloads

    nonisolated func helloJSON(libVer: String) -> String { "{\"t\":\"hello\",\"libVer\":\"\(libVer)\"}" }
    func currentLibVer() -> String { libVer }

    /// Single-frame WS boot bundle: state + queue + libVer + cached AirPlay + stream permission + EQ + live lyrics.
    func initJSON() -> String {
        let permOK = AudioStreamer.hasPermission() || isDemoMode
        let st = stateJSON(includeQueue: true)
        let ap = airPlayJSON()
        let eqMeta = eqJSON(includeProfiles: false)
        return "{\"t\":\"init\",\"libVer\":\"\(libVer)\",\"eqVer\":\"v42\",\"state\":\(st),\"airplay\":\(ap),\"stream\":{\"permissionOK\":\(permOK ? "true" : "false"),\"lossless\":true},\"eq\":\(eqMeta),\"lyrics\":\(currentLyricsJSON)}"
    }

    func currentLyricsPayload() async -> String {
        if let t = snapshot.track, t.id != currentLyricsTrackID {
            let sid = tracks[t.id]?.sid.isEmpty == false ? tracks[t.id]?.sid : (currentStoreID.isEmpty ? nil : currentStoreID)
            let p = await LyricsService.shared.lyrics(trackID: t.id, storeID: sid, title: t.name, artist: t.artist, album: t.album, duration: t.duration, demoMode: isDemoMode)
            let j = await LyricsService.shared.jsonString(for: p)
            currentLyricsTrackID = t.id
            currentLyricsJSON = j
            return j
        }
        return currentLyricsJSON
    }

    private func prefetchLyrics(for t: Track) {
        currentLyricsTrackID = t.id
        let demo = isDemoMode
        let sid = tracks[t.id]?.sid.isEmpty == false ? tracks[t.id]?.sid : (currentStoreID.isEmpty ? nil : currentStoreID)
        lyricsTask?.cancel()
        lyricsTask = Task { [weak self] in
            let p = await LyricsService.shared.lyrics(trackID: t.id, storeID: sid, title: t.name, artist: t.artist, album: t.album, duration: t.duration, demoMode: demo)
            guard !Task.isCancelled else { return }
            let j = await LyricsService.shared.jsonString(for: p)
            await MainActor.run { [weak self] in
                guard let self, self.snapshot.track?.id == t.id else { return }
                self.currentLyricsJSON = j
                let msg = "{\"t\":\"lyrics\",\"lyrics\":\(j)}"
                Task { await self.hub.broadcast(msg) }
            }
            // Background-prefetch the next 3 queued tracks into LyricsService memory/disk cache for < 1 ms instant lyrics
            let upcoming = await MainActor.run { () -> [(Track, String?)] in
                guard let q = self?.queue, q.active else { return [] }
                return (1...3).compactMap { off -> (Track, String?)? in
                    guard q.index + off < q.ids.count else { return nil }
                    let key = q.ids[q.index + off]
                    guard let tr = self?.trackFromKey(key) else { return nil }
                    return (tr, self?.storeIDForKey(key))
                }
            }
            for (u, usid) in upcoming {
                if Task.isCancelled { break }
                _ = await LyricsService.shared.lyrics(trackID: u.id, storeID: usid, title: u.name, artist: u.artist, album: u.album, duration: u.duration, demoMode: demo)
            }
        }
    }

    /// Compact string-interned columnar library JSON (v2): ~3.5x smaller raw, ~2x smaller gzip, ~4x faster client parse.
    nonisolated static func buildCompactLibraryJSON(tracks: [String: TrackMeta], libOrder: [String], playlists: [PlaylistMeta], ver: String) -> Data? {
        var strTable: [String] = []
        var strIdx: [String: Int] = [:]
        func intern(_ s: String) -> Int {
            if let hit = strIdx[s] { return hit }
            let i = strTable.count; strTable.append(s); strIdx[s] = i; return i
        }
        var rows: [[Any]] = []
        rows.reserveCapacity(tracks.count)
        for (_, m) in tracks {
            let flags = (m.c ? 1 : 0) | (m.fav ? 2 : 0)
            rows.append([m.i, m.n, intern(m.a), intern(m.al), intern(m.aa), (m.d * 10).rounded() / 10, m.tn, m.dn, m.y, intern(m.g), Int64(m.da), flags])
        }
        let pls: [[Any]] = playlists.map { p in [p.i, p.n, p.t, (p.s ? 1 : 0) | (p.ca ? 2 : 0)] }
        let obj: [String: Any] = ["v": 2, "ver": ver, "s": strTable, "t": rows, "l": libOrder, "p": pls]
        return try? JSONSerialization.data(withJSONObject: obj)
    }

    func stateJSON(includeQueue: Bool = true) -> String {
        let s = snapshot
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let rate = s.state == .playing ? (playbackRate > 0 ? playbackRate : 1.0) : 0.0
        var d: [String: Any] = [
            "t": "state", "qVer": qVer, "clients": clientCount, "serverTs": nowMs,
            "s": [
                "connected": s.connected, "state": s.state.rawValue, "pos": s.position,
                "posTs": posTimestampMs > 0 ? Int64(posTimestampMs) : nowMs, "rate": rate,
                "vol": s.volume, "mute": s.mute, "shuffle": s.shuffle, "repeat": s.repeat.rawValue,
                "eq": eq.enabled, "autoEQ": eqAutoEnabled, "eqProfile": eq.preset, "eqProfileName": eq.profileName,
                "eqReason": eq.autoReason, "autoMix": autoMixMode, "crossfadeSec": crossfadeSec
            ]
        ]
        if let t = s.track {
            d["tr"] = ["id":t.id,"pl":t.playlistID,"n":t.name,"a":t.artist,"al":t.album,"aa":t.albumArtist,"g":t.genre,"d":t.duration,"tn":t.trackNumber,"dn":t.discNumber,"fav":t.favorited]
        } else { d["tr"] = NSNull() }
        if includeQueue {
            if let q = queue {
                var catDict: [String: Any] = [:]
                for k in q.ids where k.hasPrefix("cat|") {
                    if let c = catalogMeta[k] { catDict[k] = ["id":c.id,"n":c.n,"a":c.a,"al":c.al,"d":c.d,"art":c.art,"url":c.url] }
                }
                d["q"] = ["label": q.label, "ids": q.ids, "cids": q.cids, "index": q.index, "active": q.active, "cat": catDict]
            } else {
                d["q"] = NSNull()
            }
        }
        return (try? JSONSerialization.data(withJSONObject: d)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    private func pushState(force: Bool = false, includeQueue: Bool = false) {
        let id = snapshot.track?.id ?? ""
        if !force && id == lastBroadcastTrackID && snapshot.state == lastBroadcastState && qVer == lastBroadcastQVer { return }
        lastBroadcastTrackID = id; lastBroadcastState = snapshot.state
        if includeQueue { lastBroadcastQVer = qVer }
        let msg = stateJSON(includeQueue: includeQueue)
        Task { await hub.broadcast(msg) }
    }

    func libraryPayload() -> (raw: Data, gzip: Data?, etag: String) { (cachedLibRaw, cachedLibGzip, "\"\(libVer)\"") }

    func refreshLibrary(force: Bool = false) async {
        guard !isDemoMode else { return }
        guard let res = await Task.detached(operation: { self.music.fetchLibrary() }).value else { return }
        tracks = res.tracks; libOrder = res.library; playlists = res.playlists
        rebuildTrackMatchIndex()
        libraryCount = res.library.count; playlistCount = res.playlists.count
        negArtKeys.removeAll()
        if currentArtwork == nil, snapshot.track != nil { prefetchArtwork() }
        let ver = Gzip.fnv1aHex("\(tracks.count):\(libOrder.prefix(5).joined(separator: ",")):\(playlists.count)")
        libVer = ver
        if let finalRaw = Self.buildCompactLibraryJSON(tracks: tracks, libOrder: libOrder, playlists: playlists, ver: ver) {
            cachedLibRaw = finalRaw
            cachedLibGzip = Gzip.compressBest(finalRaw)
            await hub.broadcast("{\"t\":\"library\",\"ver\":\"\(ver)\"}")
        }
    }

    /// Instant (< 1 ms) live favorite delta: mutates in-memory library + Favorite Songs playlist,
    /// pushes a tiny WS frame to all clients, and rebuilds cached HTTP library payload asynchronously.
    private func applyFavoriteDelta(trackID: String, favorited: Bool) {
        guard !trackID.isEmpty else { return }
        tracks[trackID]?.fav = favorited
        if let idx = playlists.firstIndex(where: { $0.s || $0.n.caseInsensitiveCompare("Favorite Songs") == .orderedSame }) {
            playlists[idx].t.removeAll { $0 == trackID }
            if favorited { playlists[idx].t.insert(trackID, at: 0) }
        } else if favorited {
            playlists.insert(PlaylistMeta(i: "favorites", n: "Favorite Songs", t: [trackID], s: true, ca: false), at: 0)
        }
        libVer = Gzip.fnv1aHex("\(libVer):fav:\(trackID):\(favorited ? 1 : 0)")
        let msg = "{\"t\":\"fav\",\"id\":\"\(trackID)\",\"fav\":\(favorited ? "true" : "false"),\"libVer\":\"\(libVer)\"}"
        Task { await hub.broadcast(msg) }
        let snapTracks = tracks, snapOrder = libOrder, snapPlaylists = playlists, snapVer = libVer
        libRebuildTask?.cancel()
        libRebuildTask = Task.detached(priority: .utility) { [weak self] in
            guard let raw = Self.buildCompactLibraryJSON(tracks: snapTracks, libOrder: snapOrder, playlists: snapPlaylists, ver: snapVer) else { return }
            let gz = Gzip.compressBest(raw)
            await MainActor.run { [weak self] in
                guard let self, self.libVer == snapVer else { return }
                self.cachedLibRaw = raw
                self.cachedLibGzip = gz
            }
        }
    }

    // MARK: - Native Music.app Playback, Queue & AutoMix (Single Authoritative Source)

    func play(key: String, label: String, ids: [String], context: String? = nil, shuffle: Bool = false, catalog: CatalogMeta? = nil) {
        let myGen = queueOp.bump()
        if let catalog, key.hasPrefix("cat|") { catalogMeta[key] = catalog }
        queueContextLabel = label
        let isShufflePl = shuffle || (context?.hasSuffix(":shuffle") == true)
        let cleanCtx = context?.replacingOccurrences(of: ":shuffle", with: "")

        var finalIDs = ids
        if finalIDs.isEmpty, let ctx = cleanCtx {
            if ctx == "library" { finalIDs = libOrder.map { "library|\($0)" } }
            else if ctx.hasPrefix("pl:"), let p = playlists.first(where: { $0.i == String(ctx.dropFirst(3)) }) {
                finalIDs = p.t.map { "\(p.i)|\($0)" }
            }
        }
        if finalIDs.isEmpty { finalIDs = [key] }

        if isDemoMode {
            let demoIDs = isShufflePl ? finalIDs.shuffled() : finalIDs
            let startKey = isShufflePl ? (demoIDs.first ?? key) : key
            let idx = max(0, demoIDs.firstIndex(of: startKey) ?? 0)
            queue = PlayQueue(label: label, ids: demoIDs, cids: demoIDs, index: idx, active: true)
            qVer &+= 1
            snapshot.state = .playing; snapshot.position = 0; snapshot.shuffle = isShufflePl
            posTimestampMs = Date().timeIntervalSince1970 * 1000.0; playbackRate = 1.0
            if let tr = trackFromKey(startKey) { snapshot.track = tr; prefetchLyrics(for: tr) }
            pushState(force: true, includeQueue: true)
            return
        }

        optState = .playing; stateGrace = Date().addingTimeInterval(2.0)
        optPos = 0; seekGrace = Date().addingTimeInterval(1.5)
        optShuffle = isShufflePl; shuffleGrace = Date().addingTimeInterval(3.2)
        snapshot.state = .playing; snapshot.position = 0; snapshot.shuffle = isShufflePl
        if !isShufflePl, let tr = trackFromKey(key) {
            snapshot.track = tr; optTrack = tr; trackGrace = Date().addingTimeInterval(1.6)
            prefetchLyrics(for: tr)
        }
        pushState(force: true, includeQueue: false)

        // Playlists: clear any stale manual queue so Continue Playing starts fresh, then play playlist natively in Music.app.
        if let ctx = cleanCtx, ctx.hasPrefix("pl:") {
            let pid = String(ctx.dropFirst(3))
            if playlists.contains(where: { $0.i == pid }) {
                let isFirstOrShuffle = isShufflePl || (finalIDs.first == key)
                let (_, tid) = splitKey(key)
                Task { [weak self] in
                    guard let self else { return }
                    await Task.detached { [music = self.music] in
                        music.ensureRunning()
                        _ = music.clearManualQueueOnly()
                        if isFirstOrShuffle {
                            try? music.playPlaylist(id: pid, shuffled: isShufflePl)
                        } else {
                            try? music.setShuffle(false)
                            try? music.playTrack(id: tid, inPlaylist: pid)
                        }
                    }.value
                    self.needsFullPoll = true
                    self.wakePoll(full: true)
                    self.scheduleQueueSync(ensureOpen: true, delaysMs: [250, 900, 1800])
                    try? await Task.sleep(nanoseconds: 900_000_000)
                    self.needsFullPoll = true
                    self.wakePoll(full: true)
                }
                return
            }
        }

        // Albums / Artists / Songs / Search: clear stale queue, start target track, and natively populate multi-track album/artist contexts.
        let orderedRest: [String]
        if isShufflePl && finalIDs.count > 1 {
            let shuffled = finalIDs.shuffled()
            orderedRest = Array(shuffled.dropFirst().prefix(24))
            let startK = shuffled[0]
            let (pl, id) = splitKey(startK)
            Task { [weak self] in
                guard let self else { return }
                await Task.detached { [music = self.music, op = self.queueOp] in
                    music.ensureRunning()
                    guard op.isCurrent(myGen) else { return }
                    _ = music.clearNativeQueue()
                    try? music.setShuffle(true)
                    try? music.playTrack(id: id, inPlaylist: pl)
                    if finalIDs.count <= 40 {
                        usleep(350_000)
                        guard op.isCurrent(myGen) else { return }
                        music.performBackgroundBatch {
                            _ = music.clearNativeQueue()
                            for k in orderedRest {
                                guard op.isCurrent(myGen) else { return }
                                let parts = k.split(separator: "|", maxSplits: 1)
                                let (rpl, rid) = parts.count == 2 ? (String(parts[0]), String(parts[1])) : ("library", k)
                                _ = music.insertLibraryTrackIntoNativeQueue(id: rid, inPlaylist: rpl, playNext: false)
                            }
                        }
                    }
                }.value
                guard self.queueOp.isCurrent(myGen) else { return }
                self.needsFullPoll = true
                self.wakePoll(full: true)
                await self.syncQueueFromMusic(ensureOpen: true)
            }
            return
        }

        let (pl, id) = splitKey(key)
        let startIdx = finalIDs.firstIndex(of: key) ?? 0
        let remainingAlbumTracks = (cleanCtx == nil && finalIDs.count > 1 && finalIDs.count <= 40)
            ? Array(finalIDs.dropFirst(startIdx + 1).prefix(24))
            : []
        Task { [weak self] in
            guard let self else { return }
            await Task.detached { [music = self.music, op = self.queueOp] in
                music.ensureRunning()
                guard op.isCurrent(myGen) else { return }
                _ = music.clearNativeQueue()
                try? music.setShuffle(false)
                try? music.playTrack(id: id, inPlaylist: pl)
                if !remainingAlbumTracks.isEmpty {
                    usleep(350_000)
                    guard op.isCurrent(myGen) else { return }
                    music.performBackgroundBatch {
                        _ = music.clearNativeQueue()
                        for k in remainingAlbumTracks {
                            guard op.isCurrent(myGen) else { return }
                            let parts = k.split(separator: "|", maxSplits: 1)
                            let (rpl, rid) = parts.count == 2 ? (String(parts[0]), String(parts[1])) : ("library", k)
                            _ = music.insertLibraryTrackIntoNativeQueue(id: rid, inPlaylist: rpl, playNext: false)
                        }
                    }
                }
            }.value
            guard self.queueOp.isCurrent(myGen) else { return }
            self.needsFullPoll = true
            self.wakePoll(full: true)
            self.scheduleQueueSync(ensureOpen: true, delaysMs: [250, 850])
        }
    }

    /// Native jump to any upcoming row inside Music.app's real `Continue Playing` queue.
    func queueJump(index: Int?, key: String, cid: String? = nil) {
        queueOp.bump()
        if isDemoMode {
            guard var q = queue, q.active, !q.ids.isEmpty else { play(key: key, label: "", ids: [key]); return }
            let targetIdx = (index.flatMap { q.ids.indices.contains($0) && q.ids[$0] == key ? $0 : nil })
                ?? q.ids.firstIndex(of: key) ?? 0
            q.index = targetIdx; queue = q; qVer &+= 1
            snapshot.state = .playing; snapshot.position = 0
            posTimestampMs = Date().timeIntervalSince1970 * 1000.0; playbackRate = 1.0
            if let tr = trackFromKey(q.ids[targetIdx]) { snapshot.track = tr; prefetchLyrics(for: tr) }
            pushState(force: true, includeQueue: true)
            return
        }
        let upcomingIdx: Int? = {
            if let cid, cid.hasPrefix("ax:"), let n = Int(cid.dropFirst(3)) { return n }
            if let q = queue, let i = index, i > q.index { return i - q.index - 1 }
            if let q = queue, let i = q.ids.firstIndex(of: key), i > q.index { return i - q.index - 1 }
            return nil
        }()
        if let upcomingIdx, upcomingIdx >= 0 {
            optState = .playing; stateGrace = Date().addingTimeInterval(1.4)
            optPos = 0; seekGrace = Date().addingTimeInterval(1.2)
            if let tr = trackFromKey(key) { snapshot.track = tr; optTrack = tr; trackGrace = Date().addingTimeInterval(1.8); prefetchLyrics(for: tr) }
            pushState(force: true, includeQueue: false)
            Task { [weak self] in
                guard let self else { return }
                await Task.detached { [music = self.music] in _ = music.jumpNativeQueueRow(at: upcomingIdx) }.value
                self.needsFullPoll = true
                self.wakePoll(full: true)
                self.scheduleQueueSync(ensureOpen: true, delaysMs: [220, 700])
            }
        } else {
            play(key: key, label: queueContextLabel, ids: [key])
        }
    }

    /// Inserts a library or catalog track natively into Music.app's real `Continue Playing` queue.
    func queueInsert(_ key: String, next: Bool, catalog: CatalogMeta? = nil) {
        queueOp.bump()
        if let catalog, key.hasPrefix("cat|") { catalogMeta[key] = catalog }
        if isDemoMode {
            syncDemoPosition()
            guard var q = queue, q.active else { play(key: key, label: "", ids: [key], catalog: catalog); return }
            if let ex = q.ids.firstIndex(of: key) {
                if ex == q.index { return }
                q.ids.remove(at: ex); if q.cids.indices.contains(ex) { q.cids.remove(at: ex) }
                if ex < q.index { q.index -= 1 }
            }
            let pos = next ? min(q.index + 1, q.ids.count) : q.ids.count
            q.ids.insert(key, at: pos); q.cids.insert(key, at: min(pos, q.cids.count))
            queue = q; qVer &+= 1; pushState(force: true, includeQueue: true)
            return
        }
        if key.hasPrefix("cat|"), let cat = catalog ?? catalogMeta[key], !cat.url.isEmpty {
            let act: CatalogAction = next ? .playNext : .addToQueue
            Task { [weak self] in
                guard let self else { return }
                await Task.detached { [music = self.music] in _ = music.performCatalogAction(url: cat.url, trackName: cat.n, action: act) }.value
                self.scheduleQueueSync(ensureOpen: true, delaysMs: [250, 850])
            }
            return
        }
        let (pl, id) = splitKey(key)
        Task { [weak self] in
            guard let self else { return }
            await Task.detached { [music = self.music] in
                music.ensureRunning()
                _ = music.insertLibraryTrackIntoNativeQueue(id: id, inPlaylist: pl, playNext: next)
            }.value
            await self.syncQueueFromMusic(ensureOpen: true)
            self.scheduleQueueSync(ensureOpen: true, delaysMs: [350, 950])
        }
    }

    func queueRemove(_ key: String, cid: String? = nil) {
        queueOp.bump()
        if isDemoMode {
            syncDemoPosition()
            guard var q = queue, q.active, let ex = q.ids.firstIndex(of: key), ex != q.index else { return }
            q.ids.remove(at: ex); if q.cids.indices.contains(ex) { q.cids.remove(at: ex) }
            if ex < q.index { q.index -= 1 }
            queue = q; qVer &+= 1; pushState(force: true, includeQueue: true)
            return
        }
        let upcomingIdx: Int? = {
            if let cid, cid.hasPrefix("ax:"), let n = Int(cid.dropFirst(3)) { return n }
            guard let q = queue, let i = q.ids.firstIndex(of: key), i > q.index else { return nil }
            return i - q.index - 1
        }()
        if let upcomingIdx, upcomingIdx >= 0 {
            Task { [weak self] in
                guard let self else { return }
                await Task.detached { [music = self.music] in _ = music.removeNativeQueueRow(at: upcomingIdx) }.value
                await self.syncQueueFromMusic(ensureOpen: true)
            }
        }
    }

    func queueReorder(from: Int, to: Int, cid: String? = nil, afterCid: String? = nil) {
        queueOp.bump()
        guard var q = queue, q.active, q.ids.indices.contains(from), q.ids.indices.contains(to), from != to, from != q.index else { return }
        if isDemoMode {
            syncDemoPosition()
            let item = q.ids.remove(at: from); q.ids.insert(item, at: to)
            if q.cids.indices.contains(from) { let c = q.cids.remove(at: from); q.cids.insert(c, at: min(to, q.cids.count)) }
            if from < q.index && to >= q.index { q.index -= 1 } else if from > q.index && to <= q.index { q.index += 1 }
            queue = q; qVer &+= 1; pushState(force: true, includeQueue: true)
            return
        }
        let uFrom = max(0, from - q.index - 1)
        let uTo = max(0, to - q.index - 1)
        guard uFrom != uTo else { return }
        Task { [weak self] in
            guard let self else { return }
            await Task.detached { [music = self.music] in _ = music.moveNativeQueueRow(from: uFrom, to: uTo) }.value
            await self.syncQueueFromMusic(ensureOpen: true)
        }
    }

    func clearQueue() {
        queueOp.bump()
        if isDemoMode {
            syncDemoPosition()
            if let q = queue, q.active, q.ids.indices.contains(q.index), snapshot.track != nil {
                let curCID = q.cids.indices.contains(q.index) ? [q.cids[q.index]] : []
                queue = PlayQueue(label: "", ids: [q.ids[q.index]], cids: curCID, index: 0, active: true)
            } else { queue = nil }
            qVer &+= 1; pushState(force: true, includeQueue: true)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            await Task.detached { [music = self.music] in _ = music.clearNativeQueue() }.value
            await self.syncQueueFromMusic(ensureOpen: true)
        }
    }

    /// Restores upcoming tracks after a Clear Queue Undo WITHOUT restarting the currently playing song.
    func restoreQueue(ids: [String], label: String) {
        let myGen = queueOp.bump()
        let curKey = snapshot.track.map { "\($0.playlistID.isEmpty ? "library" : $0.playlistID)|\($0.id)" } ?? ""
        let upcoming = ids.filter { !$0.isEmpty && $0 != curKey }
        if !label.isEmpty { queueContextLabel = label }
        if isDemoMode {
            syncDemoPosition()
            let finalIDs = curKey.isEmpty ? upcoming : ([curKey] + upcoming)
            queue = finalIDs.isEmpty ? nil : PlayQueue(label: label, ids: finalIDs, cids: finalIDs, index: 0, active: true)
            qVer &+= 1
            pushState(force: true, includeQueue: true)
            return
        }
        let toAppend = Array(upcoming.prefix(24))
        guard !toAppend.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            await Task.detached { [music = self.music, op = self.queueOp] in
                music.ensureRunning()
                music.performBackgroundBatch {
                    for k in toAppend {
                        guard op.isCurrent(myGen) else { return }
                        if k.hasPrefix("cat|") { continue }
                        let parts = k.split(separator: "|", maxSplits: 1)
                        let (pl, id) = parts.count == 2 ? (String(parts[0]), String(parts[1])) : ("library", k)
                        _ = music.insertLibraryTrackIntoNativeQueue(id: id, inPlaylist: pl, playNext: false)
                    }
                }
            }.value
            guard self.queueOp.isCurrent(myGen) else { return }
            await self.syncQueueFromMusic(ensureOpen: true)
        }
    }

    func autoMixJSON() -> String { "{\"mode\":\"\(autoMixMode)\",\"seconds\":\(crossfadeSec)}" }
    func setAutoMix(mode: String?, seconds: Int?) -> String {
        if let mode, ["off","crossfade","automix"].contains(mode) {
            autoMixMode = mode
            if !isDemoMode {
                let sec = seconds ?? crossfadeSec
                Task.detached { [music] in music.setNativeSongTransition(mode: mode, seconds: sec) }
            }
        }
        if let seconds { crossfadeSec = seconds }
        pushState(force: true, includeQueue: false)
        return autoMixJSON()
    }

    // MARK: - Optimistic-First Native Controls

    private func syncDemoPosition(now: Date = Date()) {
        guard isDemoMode, snapshot.state == .playing, posTimestampMs > 0 else { return }
        let nowMs = now.timeIntervalSince1970 * 1000.0
        let elapsed = max(0, (nowMs - posTimestampMs) / 1000.0)
        let dur = snapshot.track?.duration ?? 200
        snapshot.position = dur > 0 ? (snapshot.position + elapsed).truncatingRemainder(dividingBy: dur) : snapshot.position + elapsed
        posTimestampMs = nowMs
    }

    func control(_ action: String, value: Double?, key: String? = nil) async {
        let now = Date()
        switch action {
        case "playpause":
            syncDemoPosition(now: now)
            let next: PlayState = snapshot.state == .playing ? .paused : .playing
            optState = next; stateGrace = now.addingTimeInterval(0.9); snapshot.state = next
            playbackRate = next == .playing ? 1.0 : 0.0; posTimestampMs = now.timeIntervalSince1970 * 1000.0
            pushState(force: true)
            if !isDemoMode { Task.detached { [music] in try? music.playpause() } }
        case "play":
            syncDemoPosition(now: now)
            optState = .playing; stateGrace = now.addingTimeInterval(0.9); snapshot.state = .playing
            playbackRate = 1.0; posTimestampMs = now.timeIntervalSince1970 * 1000.0
            pushState(force: true)
            if !isDemoMode { Task.detached { [music] in try? music.play() } }
        case "pause":
            syncDemoPosition(now: now)
            optState = .paused; stateGrace = now.addingTimeInterval(0.9); snapshot.state = .paused
            playbackRate = 0.0; posTimestampMs = now.timeIntervalSince1970 * 1000.0
            pushState(force: true)
            if !isDemoMode { Task.detached { [music] in try? music.pause() } }
        case "seek":
            let p = max(0, value ?? 0); optPos = p; seekGrace = now.addingTimeInterval(1.0); snapshot.position = p
            posTimestampMs = now.timeIntervalSince1970 * 1000.0
            pushState(force: true)
            if !isDemoMode { Task.detached { [music] in try? music.seek(p) } }
        case "volume":
            if AudioStreamer.shared.activeClientCount > 0 { return }
            let v = max(0, min(100, Int(value ?? 0))); optVol = v; volGrace = now.addingTimeInterval(1.2); snapshot.volume = v; snapshot.mute = (v == 0)
            pushState(force: true)
            if !isDemoMode { Task.detached { [music] in try? music.setVolume(v) } }
        case "mute":
            if AudioStreamer.shared.activeClientCount > 0 { return }
            let m = (value ?? 0) != 0; snapshot.mute = m; pushState(force: true)
            if !isDemoMode { Task.detached { [music] in try? music.setMute(m) } }
        case "shuffle":
            let s = (value ?? 0) != 0
            optShuffle = s; shuffleGrace = now.addingTimeInterval(1.8)
            snapshot.shuffle = s; pushState(force: true)
            if !isDemoMode {
                Task { [weak self] in
                    guard let self else { return }
                    await Task.detached { [music = self.music] in try? music.setShuffle(s) }.value
                    self.needsFullPoll = true
                    self.wakePoll(full: true)
                    self.scheduleQueueSync(ensureOpen: true, delaysMs: [300, 900])
                }
            } else if var q = queue, q.active, q.ids.count > 2 {
                let cur = q.ids[q.index]
                var rest = q.ids.enumerated().filter { $0.offset != q.index }.map(\.element)
                if s { rest.shuffle() }
                q.ids = [cur] + rest; q.cids = q.ids; q.index = 0
                queue = q; qVer &+= 1; pushState(force: true, includeQueue: true)
            }
        case "repeat":
            let r: RepeatMode = value == 2 ? .all : (value == 1 ? .one : .off); snapshot.repeat = r; pushState(force: true)
            if !isDemoMode { Task.detached { [music] in try? music.setRepeat(r) } }
        case "favorite":
            let f = (value ?? 0) != 0
            favGrace = now.addingTimeInterval(2.5)
            let target = key.map(splitKey)
            let tid = target?.id ?? snapshot.track?.id ?? ""
            if var t = snapshot.track, (key == nil || t.id == tid) { t.favorited = f; snapshot.track = t }
            if !tid.isEmpty { applyFavoriteDelta(trackID: tid, favorited: f) }
            pushState(force: true)
            if !isDemoMode {
                Task.detached { [music] in
                    if let target { try? music.setFavorite(trackID: target.id, inPlaylist: target.pl, f) }
                    else { try? music.setFavorite(f) }
                }
            }
        case "next":
            optPos = 0; seekGrace = now.addingTimeInterval(1.0)
            if isDemoMode {
                if var q = queue, q.active, q.index + 1 < q.ids.count {
                    q.index += 1; queue = q; qVer &+= 1
                    if let tr = trackFromKey(q.ids[q.index]) { snapshot.track = tr; snapshot.position = 0; posTimestampMs = now.timeIntervalSince1970 * 1000.0; playbackRate = snapshot.state == .playing ? 1.0 : 0.0; prefetchLyrics(for: tr) }
                    pushState(force: true, includeQueue: true)
                }
            } else {
                Task.detached { [music] in try? music.next() }
                scheduleQueueSync(ensureOpen: false, delaysMs: [350, 900])
            }
        case "previous":
            syncDemoPosition(now: now)
            if snapshot.position > 3.5 {
                optPos = 0; seekGrace = now.addingTimeInterval(1.0); snapshot.position = 0; posTimestampMs = now.timeIntervalSince1970 * 1000.0
                pushState(force: true)
                if !isDemoMode { Task.detached { [music] in try? music.seek(0) } }
            } else if isDemoMode {
                if var q = queue, q.active, q.index > 0 {
                    q.index -= 1; queue = q; qVer &+= 1
                    if let tr = trackFromKey(q.ids[q.index]) { snapshot.track = tr; snapshot.position = 0; posTimestampMs = now.timeIntervalSince1970 * 1000.0; playbackRate = snapshot.state == .playing ? 1.0 : 0.0; prefetchLyrics(for: tr) }
                    pushState(force: true, includeQueue: true)
                }
            } else {
                Task.detached { [music] in try? music.previous() }
                scheduleQueueSync(ensureOpen: false, delaysMs: [350, 900])
            }
        default: break
        }
    }

    // MARK: - Smart Auto-EQ

    private func resolvedEQTarget() -> EQOutputTarget {
        let pref = eqOutputTarget
        if pref != .auto { return pref }
        if let streamDID = AudioStreamer.shared.activeStreamingDeviceIDs.first {
            return eqTarget(forDeviceID: streamDID)
        }
        if AudioStreamer.shared.activeClientCount > 0 { return .airpods }
        if let data = cachedAirPlay.data(using: .utf8),
           let arr = try? JSONDecoder().decode([AirPlayDeviceInfo].self, from: data),
           let sel = arr.first(where: { $0.selected }) {
            let n = (sel.name + " " + sel.kind).lowercased()
            if n.contains("airpods") || n.contains("bluetooth") || n.contains("headphone") || n.contains("beats") || n.contains("buds") { return .airpods }
            if n.contains("iphone") { return .iphone }
            if n.contains("speaker") || n.contains("macbook") || n.contains("imac") || n.contains("homepod") || n.contains("studio") || n.contains("mini") { return .speaker }
        }
        return .airpods
    }

    func eqJSON(includeProfiles: Bool = true) -> String {
        let res = resolvedEQTarget()
        var d: [String: Any] = [
            "enabled": eq.enabled, "preamp": eq.preamp, "bands": eq.bands,
            "preset": eq.preset, "profileName": eq.profileName,
            "autoEQ": eqAutoEnabled, "autoReason": eq.autoReason,
            "outputTarget": eqOutputTarget.rawValue, "resolvedTarget": res.rawValue,
            "deviceTargets": deviceEQTargets
        ]
        if includeProfiles { d["profiles"] = cachedProfilesObj }
        return (try? JSONSerialization.data(withJSONObject: d)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    private func pushEQ() {
        let msg = "{\"t\":\"eq\",\"eq\":\(eqJSON(includeProfiles: false))}"
        Task { await hub.broadcast(msg) }
    }

    func refreshEQ() async {
        guard !isDemoMode else { return }
        if let r = await Task.detached(operation: { self.music.readEQ() }).value {
            eq.enabled = r.enabled; eq.preamp = r.preamp; eq.bands = r.bands
            if let m = EQCatalog.matchingProfile(preamp: r.preamp, bands: r.bands, target: resolvedEQTarget()) { eq.preset = m.id; eq.profileName = m.name }
            eqPrimed = true
        }
    }

    func applyEQ(enabled: Bool? = nil, preamp: Double? = nil, band: (Int, Double)? = nil, profileID: String? = nil, autoEQ: Bool? = nil, fallbackID: String? = nil, outputTarget: String? = nil, deviceID: String? = nil, deviceTarget: String? = nil, action: String? = nil) async {
        if let autoEQ { eqAutoEnabled = autoEQ; eq.autoEQ = autoEQ }
        if let fallbackID { eqFallbackID = fallbackID }
        var recomputeProfile = false
        if let ot = outputTarget, let parsed = EQOutputTarget(rawValue: ot) {
            eqOutputTarget = parsed
            recomputeProfile = true
        }
        if let did = deviceID, !did.isEmpty, let dt = deviceTarget, let parsed = EQOutputTarget(rawValue: dt), parsed != .auto {
            var map = deviceEQTargets
            map[did] = parsed.rawValue
            deviceEQTargets = map
            recomputeProfile = true
        }
        if action == "flatten" {
            eq.preset = "reference-flat"; eq.profileName = "Reference Flat"; eq.preamp = 0; eq.bands = Array(repeating: 0, count: 10); eq.autoReason = "Flattened"
            if !isDemoMode { Task.detached { [music] in try? music.writeManual(preamp: 0, bands: Array(repeating: 0, count: 10)) } }
        } else if action == "rematch", let t = snapshot.track {
            eqManualOverrideID = ""; await runSmartAutoEQ(for: t); return
        }
        let target = resolvedEQTarget()
        if let pid = profileID ?? (recomputeProfile && eq.preset != "custom" ? eq.preset : nil), let p = EQCatalog.profile(id: pid) {
            let comp = EQCatalog.composed(profile: p, target: target)
            eq.preset = p.id; eq.profileName = p.name; eq.preamp = comp.preamp; eq.bands = comp.bands; eqActiveProfileID = p.id
            if profileID != nil {
                eq.enabled = true
                eqManualOverrideID = snapshot.track?.id ?? ""
                eq.autoReason = "Manual: \(p.name) (\(target.shortLabel))"
            } else if recomputeProfile {
                let base = eq.autoReason.components(separatedBy: " · ").first ?? p.name
                eq.autoReason = "\(base) · \(target.shortLabel)"
            }
            if !isDemoMode && eq.enabled {
                let pr = comp.preamp, bs = comp.bands
                Task.detached { [music] in try? music.writeManual(preamp: pr, bands: bs); try? music.setEQEnabled(true, ensureManual: true) }
            }
        }
        if let pr = preamp { eq.preamp = pr; eq.preset = "custom"; eq.profileName = "Custom"; if !isDemoMode { Task.detached { [music] in try? music.setEQBand(index: 0, value: pr) } } }
        if let (idx, v) = band, (1...10).contains(idx) { eq.bands[idx - 1] = v; eq.preset = "custom"; eq.profileName = "Custom"; if !isDemoMode { Task.detached { [music] in try? music.setEQBand(index: idx, value: v) } } }
        if let en = enabled { eq.enabled = en; if !isDemoMode { let ensure = en && !eqPrimed; Task.detached { [music] in try? music.setEQEnabled(en, ensureManual: ensure) } } }
        pushEQ(); pushState(force: true)
    }

    private func runSmartAutoEQ(for t: Track) async {
        guard eqAutoEnabled, t.id != eqManualOverrideID else { return }
        var genre = t.genre
        var input = TrackEQInput(title: t.name, artist: t.artist, album: t.album, genre: genre, year: 0)
        if SmartEQEngine.needsGenreEnrichment(input) && !isDemoMode {
            let ck = "\(t.artist.lowercased())|\(t.name.lowercased())"
            if let hit = genreCache[ck] { genre = hit }
            else if let g = await Self.fetchGenre(artist: t.artist, title: t.name) { genreCache[ck] = g; genre = g }
            input = TrackEQInput(title: t.name, artist: t.artist, album: t.album, genre: genre, year: 0)
        }
        let res = SmartEQEngine.match(input, fallbackID: eqFallbackID)
        let target = resolvedEQTarget()
        let comp = EQCatalog.composed(profile: res.profile, target: target)
        eq.preset = res.profile.id; eq.profileName = res.profile.name; eq.preamp = comp.preamp
        eq.bands = comp.bands; eq.autoReason = "\(res.reason) · \(target.shortLabel)"; eq.enabled = true; eqActiveProfileID = res.profile.id
        if !isDemoMode {
            let pr = comp.preamp, bs = comp.bands
            Task.detached { [music] in try? music.writeManual(preamp: pr, bands: bs); try? music.setEQEnabled(true, ensureManual: true) }
        }
        pushEQ(); pushState(force: true)
    }

    nonisolated private static func fetchGenre(artist: String, title: String) async -> String? {
        guard var c = URLComponents(string: "https://itunes.apple.com/search") else { return nil }
        c.queryItems = [.init(name: "term", value: "\(artist) \(title)"), .init(name: "entity", value: "song"), .init(name: "limit", value: "1")]
        guard let url = c.url, let (data, _) = try? await URLSession.shared.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let first = (obj["results"] as? [[String: Any]])?.first else { return nil }
        return first["primaryGenreName"] as? String
    }

    // MARK: - Catalog Search (Cached) & Actions

    func catalogSearch(_ q: String) async -> String {
        let key = q.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard key.count >= 2 else { return "[]" }
        if let hit = searchCache[key], Date().timeIntervalSince(hit.at) < 600 { return hit.json }
        guard var c = URLComponents(string: "https://itunes.apple.com/search") else { return "[]" }
        c.queryItems = [.init(name: "term", value: q), .init(name: "entity", value: "song"), .init(name: "media", value: "music"), .init(name: "limit", value: "15")]
        guard let url = c.url, let (data, _) = try? await URLSession.shared.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = obj["results"] as? [[String: Any]] else { return "[]" }
        var out: [[String: Any]] = []
        out.reserveCapacity(results.count)
        for r in results {
            let art = (r["artworkUrl100"] as? String ?? "").replacingOccurrences(of: "100x100bb", with: "300x300bb")
            let ms = (r["trackTimeMillis"] as? NSNumber)?.doubleValue ?? 0
            out.append([
                "n": r["trackName"] as? String ?? "",
                "a": r["artistName"] as? String ?? "",
                "al": r["collectionName"] as? String ?? "",
                "art": art,
                "url": r["trackViewUrl"] as? String ?? "",
                "id": (r["trackId"] as? NSNumber)?.stringValue ?? "",
                "d": ms / 1000.0,
                "g": r["primaryGenreName"] as? String ?? "",
                "preview": r["previewUrl"] as? String ?? ""
            ])
        }
        let json = (try? JSONSerialization.data(withJSONObject: out)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        if searchCache.count > 64 { searchCache.removeAll() }
        searchCache[key] = (Date(), json)
        return json
    }

    func executeCatalogAction(meta: CatalogMeta, mode: String) async -> (ok: Bool, error: String?) {
        let key = "cat|\(meta.id)"; catalogMeta[key] = meta
        if isDemoMode {
            if mode == "play" {
                let tr = Track(id: meta.id, playlistID: "cat", name: meta.n, artist: meta.a, album: meta.al, albumArtist: meta.a, genre: meta.genre ?? "", duration: meta.d, trackNumber: 1, discNumber: 1, favorited: false)
                snapshot.track = tr; snapshot.state = .playing; snapshot.position = 0
                queue = PlayQueue(label: meta.al, ids: [key], cids: [key], index: 0, active: true); qVer &+= 1; pushState(force: true, includeQueue: true)
            } else { queueInsert(key, next: mode == "next", catalog: meta) }
            return (true, nil)
        }
        guard music.isAccessibilityTrusted(prompt: false) else {
            if mode == "play", let p = meta.preview, !p.isEmpty {
                activePreview = meta; Task.detached { [music] in try? music.playStreamURL(p) }
                return (true, "preview_fallback")
            }
            return (false, "accessibility_required")
        }
        let act: CatalogAction = mode == "next" ? .playNext : (mode == "later" ? .addToQueue : (mode == "add" ? .addToLibrary : .play))
        if mode == "play" {
            queueContextLabel = meta.al
            let tr = Track(id: meta.id, playlistID: "cat", name: meta.n, artist: meta.a, album: meta.al, albumArtist: meta.a, genre: meta.genre ?? "", duration: meta.d, trackNumber: 1, discNumber: 1, favorited: false)
            snapshot.track = tr; optTrack = tr; trackGrace = Date().addingTimeInterval(3.5)
            snapshot.state = .playing; optState = .playing; stateGrace = Date().addingTimeInterval(2.5)
            snapshot.position = 0; optPos = 0; seekGrace = Date().addingTimeInterval(2.0)
            currentStoreID = meta.id
            prefetchLyrics(for: tr)
            pushState(force: true, includeQueue: false)
        }
        Task.detached { [music] in _ = music.performCatalogAction(url: meta.url, trackName: meta.n, action: act) }
        if mode != "add" { scheduleQueueSync(ensureOpen: true, delaysMs: [900, 1900]) }
        return (true, nil)
    }

    // MARK: - Deterministic Artwork Cache + ImageIO Resizer

    private func prefetchArtwork() {
        guard let t = snapshot.track else { currentArtwork = nil; return }
        Task {
            self.currentArtwork = (await self.sizedArtwork(trackID: t.id, playlist: t.playlistID, width: 600)).flatMap(NSImage.init(data:))
            // Pre-warm next 2 queued tracks' 600px covers into server RAM cache for 0 ms skip artwork
            if let q = self.queue, q.active {
                for off in 1...2 where q.index + off < q.ids.count {
                    let k = q.ids[q.index + off]
                    if k.hasPrefix("cat|") { continue }
                    let (pl, id) = self.splitKey(k)
                    _ = await self.sizedArtwork(trackID: id, playlist: pl, width: 600)
                }
            }
        }
    }

    func sizedArtwork(trackID: String, playlist: String, width: Int) async -> Data? {
        let w = [96, 160, 300, 600, 1200].first(where: { $0 >= width }) ?? 600
        let cacheKey = isDemoMode ? "demo|\(trackID)|\(w)" : (trackID == "__playlist__" ? "pl|\(playlist)|\(w)" : "tr|\(trackID)|\(w)")
        if negArtKeys.contains(cacheKey) { return nil }
        let nsKey = cacheKey as NSString
        if let hit = artCache.object(forKey: nsKey) { return hit as Data }
        let file = artDir.appendingPathComponent("\(Gzip.fnv1aHex(cacheKey)).jpg")
        if let d = try? Data(contentsOf: file) { artCache.setObject(d as NSData, forKey: nsKey); return d }

        if isDemoMode {
            let tid = trackID == "__playlist__" ? (playlists.first { $0.i == playlist }?.t.first ?? trackID) : trackID
            if let s = Self.demoArtURLs[tid]?.replacingOccurrences(of: "600x600bb", with: "\(min(w, 600))x\(min(w, 600))bb"),
               let u = URL(string: s), let (bytes, _) = try? await URLSession.shared.data(from: u),
               let jpg = Self.jpegThumbnail(from: bytes, maxDim: w) {
                artCache.setObject(jpg as NSData, forKey: nsKey); try? jpg.write(to: file, options: .atomic); return jpg
            }
            return Self.demoArt(seed: tid, size: min(600, max(96, w)))
        }

        var raw: Data?
        if trackID == "__playlist__" {
            raw = await Task.detached { self.music.playlistArtwork(forPlaylistID: playlist)?.0 }.value
        } else {
            if snapshot.track?.id == trackID {
                let expTitle = snapshot.track?.name, expArtist = snapshot.track?.artist
                if let mr = await Task.detached(operation: { MediaRemote.artwork(expectedTitle: expTitle, expectedArtist: expArtist) }).value {
                    raw = mr.data
                }
            }
            if raw == nil { raw = music.itLibraryArtwork(trackID: trackID) }
            if raw == nil {
                if let m = tracks[trackID],
                   let url = await Self.fetchArtURL(artist: m.a, album: m.al, track: m.n, w: w),
                   let (d, _) = try? await URLSession.shared.data(from: url), !d.isEmpty {
                    raw = d
                } else if let t = snapshot.track, t.id == trackID,
                          let url = await Self.fetchArtURL(artist: t.artist, album: t.album, track: t.name, w: w),
                          let (d, _) = try? await URLSession.shared.data(from: url), !d.isEmpty {
                    raw = d
                }
            }
            if raw == nil, let artStr = catalogMeta["cat|\(trackID)"]?.art,
               let url = URL(string: artStr.replacingOccurrences(of: "300x300bb", with: "\(min(w, 600))x\(min(w, 600))bb")),
               let (d, _) = try? await URLSession.shared.data(from: url), !d.isEmpty { raw = d }
            if raw == nil { raw = await Task.detached { self.music.artwork(forTrackID: trackID, inPlaylist: playlist)?.0 }.value }
        }
        guard let bytes = raw, let jpg = Self.jpegThumbnail(from: bytes, maxDim: w) else {
            if !tracks.isEmpty || isDemoMode { negArtKeys.insert(cacheKey) }
            return nil
        }
        artCache.setObject(jpg as NSData, forKey: nsKey)
        try? jpg.write(to: file, options: .atomic)
        return jpg
    }

    nonisolated private static func fetchArtURL(artist: String, album: String, track: String, w: Int) async -> URL? {
        let term = album.isEmpty ? "\(artist) \(track)" : "\(artist) \(album)"
        guard var c = URLComponents(string: "https://itunes.apple.com/search") else { return nil }
        c.queryItems = [.init(name: "term", value: term), .init(name: "entity", value: album.isEmpty ? "song" : "album"), .init(name: "limit", value: "2")]
        guard let url = c.url, let (data, _) = try? await URLSession.shared.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let first = (obj["results"] as? [[String: Any]])?.first,
              let art = first["artworkUrl100"] as? String else { return nil }
        return URL(string: art.replacingOccurrences(of: "100x100bb", with: "\(min(w, 600))x\(min(w, 600))bb"))
    }

    nonisolated private static func jpegThumbnail(from data: Data, maxDim: Int) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxDim
              ] as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.76] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? (out as Data) : nil
    }

    // MARK: - Demo Fixtures (Verified Pop Catalog)

    private static let demoArtURLs: [String: String] = [
        "1538003843": "https://is1-ssl.mzstatic.com/image/thumb/Music116/v4/6c/11/d6/6c11d681-aa3a-d59e-4c2e-f77e181026ab/190295092665.jpg/600x600bb.jpg",
        "1505683988": "https://is1-ssl.mzstatic.com/image/thumb/Music125/v4/03/e1/67/03e167d6-ee05-eb32-55e9-c5040f55a8bf/20UMGIM21166.rgb.jpg/600x600bb.jpg",
        "1752214923": "https://is1-ssl.mzstatic.com/image/thumb/Music221/v4/a1/1c/ca/a11ccab6-7d4c-e041-d028-998bcebeb709/24UMGIM61704.rgb.jpg/600x600bb.jpg",
        "1739659142": "https://is1-ssl.mzstatic.com/image/thumb/Music211/v4/92/9f/69/929f69f1-9977-3a44-d674-11f70c852d1b/24UMGIM36186.rgb.jpg/600x600bb.jpg",
        "1657869393": "https://is1-ssl.mzstatic.com/image/thumb/Music122/v4/bd/3b/a9/bd3ba9fb-9609-144f-bcfe-ead67b5f6ab3/196589564931.jpg/600x600bb.jpg",
        "1468058171": "https://is1-ssl.mzstatic.com/image/thumb/Music125/v4/49/3d/ab/493dab54-f920-9043-6181-80993b8116c9/19UMGIM53909.rgb.jpg/600x600bb.jpg",
        "1615585008": "https://is1-ssl.mzstatic.com/image/thumb/Music126/v4/2a/19/fb/2a19fb85-2f70-9e44-f2a9-82abe679b88e/886449990061.jpg/600x600bb.jpg",
        "1146195714": "https://is1-ssl.mzstatic.com/image/thumb/Music115/v4/bb/45/68/bb4568f3-68cd-619d-fbcb-4e179916545d/BlondCover-Final.jpg/600x600bb.jpg",
        "697195462":  "https://is1-ssl.mzstatic.com/image/thumb/Music221/v4/fd/4a/77/fd4a77db-0ebc-d043-41a2-f32fa1bb0fb4/dj.qrikkdwj.jpg/600x600bb.jpg",
        "1440870375": "https://is1-ssl.mzstatic.com/image/thumb/Music115/v4/b5/92/bb/b592bb72-52e3-e756-9b26-9f56d08f47ab/16UMGIM67864.rgb.jpg/600x600bb.jpg"
    ]

    private func loadDemoLibrary() {
        let demo: [(String, String, String, String, String, Double, Int, Int)] = [
            ("1538003843", "Levitating", "Dua Lipa", "Future Nostalgia", "Pop", 203.8, 5, 2020),
            ("1505683988", "Blinding Lights", "The Weeknd", "After Hours (Deluxe)", "R&B/Soul", 200.0, 9, 2019),
            ("1752214923", "Espresso", "Sabrina Carpenter", "Short n' Sweet", "Pop", 175.5, 7, 2024),
            ("1739659142", "BIRDS OF A FEATHER", "Billie Eilish", "HIT ME HARD AND SOFT", "Alternative", 210.4, 4, 2024),
            ("1657869393", "Kill Bill", "SZA", "SOS", "R&B/Soul", 153.9, 2, 2022),
            ("1468058171", "Cruel Summer", "Taylor Swift", "Lover", "Pop", 178.4, 2, 2019),
            ("1615585008", "As It Was", "Harry Styles", "Harry's House", "Pop", 167.3, 4, 2022),
            ("1146195714", "Pink + White", "Frank Ocean", "Blonde", "Pop", 184.5, 3, 2016),
            ("697195462", "One More Time", "Daft Punk", "Discovery", "Dance", 320.4, 1, 2000),
            ("1440870375", "Starboy (feat. Daft Punk)", "The Weeknd", "Starboy", "R&B/Soul", 230.5, 1, 2016)
        ]
        let now = Date().timeIntervalSince1970
        tracks = [:]; libOrder = []
        let favSet: Set<String> = ["1538003843","1505683988","1752214923","1739659142","1657869393","1468058171"]
        for (i, r) in demo.enumerated() {
            tracks[r.0] = TrackMeta(i: r.0, n: r.1, a: r.2, al: r.3, aa: r.2, d: r.5, tn: r.6, dn: 1, y: r.7, g: r.4, da: now - Double(i * 3600), fav: favSet.contains(r.0))
            libOrder.append(r.0)
        }
        playlists = [
            PlaylistMeta(i: "DEMOPL01", n: "Favorite Songs", t: ["1538003843","1505683988","1752214923","1739659142","1657869393","1468058171"], s: true, ca: false),
            PlaylistMeta(i: "DEMOPL02", n: "Pop Essentials", t: ["1538003843","1615585008","1146195714","697195462","1440870375"], s: false, ca: false)
        ]
        libraryCount = libOrder.count; playlistCount = playlists.count; libVer = "demo-v3"
        musicRunning = true; automationOK = true; accessibilityOK = true
        if let raw = Self.buildCompactLibraryJSON(tracks: tracks, libOrder: libOrder, playlists: playlists, ver: libVer) { cachedLibRaw = raw; cachedLibGzip = Gzip.compressBest(raw) }
        let firstTr = Track(id: "1538003843", playlistID: "library", name: "Levitating", artist: "Dua Lipa", album: "Future Nostalgia", albumArtist: "Dua Lipa", genre: "Pop", duration: 203.8, trackNumber: 5, discNumber: 1, favorited: true)
        snapshot = PlayerSnapshot(connected: true, state: .playing, position: 68, volume: 72, mute: false, shuffle: false, repeat: .off, track: firstTr, eqEnabled: true)
        posTimestampMs = Date().timeIntervalSince1970 * 1000.0; playbackRate = 1.0
        let demoKeys = libOrder.map { "library|\($0)" }
        queue = PlayQueue(label: "Library", ids: demoKeys, cids: demoKeys, index: 0, active: true)
        let pop = EQCatalog.profile(id: "modern-pop")!
        eq = EQState(enabled: true, preamp: pop.preamp, bands: pop.bands, preset: pop.id, profileName: pop.name, autoEQ: true, autoReason: "Matched Pop")
        prefetchLyrics(for: firstTr)
        Task { self.currentArtwork = (await self.sizedArtwork(trackID: "1538003843", playlist: "library", width: 600)).flatMap(NSImage.init(data:)); await self.refreshAirPlayCache() }
    }

    nonisolated static func demoArt(seed: String, size: Int) -> Data? {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let hue = CGFloat(abs(seed.utf8.reduce(0) { $0 &* 31 &+ Int($1) }) % 360) / 360
        NSGradient(starting: NSColor(hue: hue, saturation: 0.72, brightness: 0.85, alpha: 1), ending: NSColor(hue: (hue + 0.14).truncatingRemainder(dividingBy: 1), saturation: 0.78, brightness: 0.28, alpha: 1))?.draw(in: NSRect(x: 0, y: 0, width: size, height: size), angle: -40)
        NSGraphicsContext.restoreGraphicsState(); return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }
}
