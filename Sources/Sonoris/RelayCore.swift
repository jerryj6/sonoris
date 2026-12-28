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
    @Published var dacpPaired = DACPClient.shared.isPaired
    @Published var dacpConnected = DACPClient.shared.isConnected
    @Published var dacpPairingPIN: String? = nil
    @Published var dspEngineLive = false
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
        refreshDACPStatus()
    }

    func refreshDACPStatus() {
        dacpPaired = dacp.isPaired
        dacpConnected = dacp.isConnected
        dacpPairingPIN = dacp.activePairingPIN
    }

    func startDACPPairing() {
        guard !isDemoMode else { return }
        dacpPairingPIN = dacp.startPairing()
        dacpPaired = dacp.isPaired
        dacpConnected = dacp.isConnected
    }

    func cancelDACPPairing() {
        dacp.stopPairing()
        refreshDACPStatus()
    }

    func unpairDACP() {
        dacp.unpair()
        refreshDACPStatus()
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
    nonisolated let dacp = DACPClient.shared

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
    var lastTransitionMode: String {
        get {
            let v = UserDefaults.standard.string(forKey: "sonorisLastTransitionMode") ?? "automix"
            return (v == "crossfade" || v == "automix") ? v : "automix"
        }
        set {
            if newValue == "crossfade" || newValue == "automix" {
                UserDefaults.standard.set(newValue, forKey: "sonorisLastTransitionMode")
            }
        }
    }
    var eqMode: String {
        get { UserDefaults.standard.string(forKey: "sonorisEQMode") ?? "10band" }
        set { UserDefaults.standard.set(newValue, forKey: "sonorisEQMode") }
    }
    private var parametricBands: [ParametricBand] = ParametricBand.from10Bands(Array(repeating: 0, count: 10))
    private var musicEQSilencedForDSP = false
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
    private var queueConducting = false
    private var conductorExpectedTrackID = ""
    private var conductorTransitionGrace = Date.distantPast
    private var conductorAdvanceLock = Date.distantPast
    private var conductorWasPlaying = false
    private var preShuffleUpcoming: [String]? = nil
    private var posCalibTask: Task<Void, Never>?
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
    private var cachedProfilesObj: [[String: Any]] = EQCatalog.profiles.map { p in
        let pb = p.parametricBands.map { ["freq": $0.freq, "gain": $0.gain, "q": $0.q, "type": $0.type.rawValue, "enabled": $0.enabled] as [String: Any] }
        return ["id": p.id, "name": p.name, "category": p.category, "description": p.description, "tags": p.tags, "preamp": p.preamp, "bands": p.bands, "parametric": pb]
    }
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
    private var djMeterTask: Task<Void, Never>?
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
        dacp.onStatusChanged = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasConnected = self.dacpConnected
                self.refreshDACPStatus()
                if !wasConnected && self.dacpConnected && !self.queueConducting {
                    await self.syncQueueFromMusic(ensureOpen: false)
                }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            CoreAudioTap.shared.stop()
            DACPClient.shared.logout()
        }
        CoreAudioTap.shared.onActiveChanged = { [weak self] live in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.dspEngineLive = live
                if live && !self.musicEQSilencedForDSP {
                    self.musicEQSilencedForDSP = true
                    Task.detached { [music = self.music] in try? music.setEQEnabled(false, ensureManual: false) }
                } else if !live {
                    self.musicEQSilencedForDSP = false
                }
                self.pushEQ()
            }
        }
        loadSavedParametricBands()
        syncDSPEngine()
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
            if let self, self.dacp.isPaired {
                _ = await Task.detached { self.dacp.connect(force: false) }.value
                self.refreshDACPStatus()
            }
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

    func syncClientCount() async {
        let online = await hub.activeDeviceIDs
        syncOnlineDevices(online)
        clientCount = await hub.count
        updateDJMeterLoop()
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
            if newState == .playing { conductorWasPlaying = true }
            else if newState == .paused { conductorWasPlaying = false }

            // Conductor auto-advance: when a `once true` or cleared-queue track ends, Music.app immediately fires Stopped.
            if queueConducting && newState == .stopped && conductorWasPlaying && now >= conductorAdvanceLock && now >= stateGrace {
                advanceConductor(direction: 1)
                return
            }

            if now >= stateGrace { snapshot.state = newState; playbackRate = newState == .playing ? 1.0 : 0.0 }
            if newState == .stopped && !queueConducting {
                snapshot.track = nil
                snapshot.position = 0; posTimestampMs = now.timeIntervalSince1970 * 1000.0; playbackRate = 0.0
                clearLyricsState(broadcast: true)
                pushState(force: true, includeQueue: false)
            } else if let pidNum = info["PersistentID"] as? NSNumber {
                let hexID = String(format: "%016llX", pidNum.uint64Value)
                // If user manually picked a different track directly inside Music.app on Mac, yield Conductor back to native mirror.
                if queueConducting && now >= conductorTransitionGrace && !conductorExpectedTrackID.isEmpty && hexID != conductorExpectedTrackID {
                    queueConducting = false
                    conductorExpectedTrackID = ""
                    queueContextLabel = ""
                    preShuffleUpcoming = nil
                }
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
                    if let t = snapshot.track { prefetchLyrics(for: t) }
                    pushState(force: true, includeQueue: false)
                    schedulePosCalibration()
                    if !queueConducting { scheduleQueueSync(ensureOpen: false, delaysMs: [180, 650]) }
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

    /// Rapid post-transition clock calibration so lyrics lock tightly even on cloud-buffered Apple Music tracks.
    private func schedulePosCalibration() {
        guard !isDemoMode else { return }
        posCalibTask?.cancel()
        posCalibTask = Task { [weak self] in
            for delayNs: UInt64 in [380_000_000, 750_000_000] {
                try? await Task.sleep(nanoseconds: delayNs)
                if Task.isCancelled { return }
                guard let self, self.music.isRunning() else { return }
                let f = await Task.detached { self.music.fastPoll() }.value
                if Task.isCancelled { return }
                if f.connected && f.state == .playing && !f.trackID.isEmpty && f.trackID == self.snapshot.track?.id {
                    self.snapshot.position = f.position
                    self.posTimestampMs = f.posTsMs
                    self.playbackRate = 1.0
                    self.seekGrace = Date.distantPast
                    self.pushState(force: true, includeQueue: false)
                }
            }
        }
    }

    private func clearLyricsState(broadcast: Bool) {
        lyricsTask?.cancel()
        let had = !currentLyricsTrackID.isEmpty
        currentLyricsTrackID = ""
        currentLyricsJSON = "{\"trackId\":\"\",\"sync\":\"none\",\"source\":\"none\",\"lines\":[]}"
        if broadcast && had {
            let msg = "{\"t\":\"lyrics\",\"lyrics\":\(currentLyricsJSON)}"
            Task { await self.hub.broadcast(msg) }
        }
    }

    /// Computes an honest Up Next context label: returns a playlist or album name ONLY if upcoming tracks genuinely belong to it; otherwise "" ("Playing next").
    private func computeQueueLabel(nativeSource: String = "", hasManualQueue: Bool = false, upcomingIDs: [String], currentTrack: Track?, explicitContext: String = "") -> String {
        guard !upcomingIDs.isEmpty else { return "" }
        let sampleKeys = Array(upcomingIDs.prefix(12))
        let libIDs: [String] = sampleKeys.compactMap { k in
            guard !k.hasPrefix("cat|") else { return nil }
            let (_, tid) = splitKey(k)
            return tracks[tid] != nil ? tid : nil
        }

        // 1. Verify playlist match (if Music.app or explicit context names a playlist AND upcoming tracks belong to it)
        let candidatePlName = !explicitContext.isEmpty ? explicitContext : (!hasManualQueue ? nativeSource : "")
        if !candidatePlName.isEmpty && !libIDs.isEmpty {
            if let pl = playlists.first(where: { $0.n.caseInsensitiveCompare(candidatePlName) == .orderedSame }) {
                let plSet = Set(pl.t)
                if libIDs.allSatisfy({ plSet.contains($0) }) { return pl.n }
            }
        }
        // Also check if current track's playlist owns all upcoming tracks
        if !hasManualQueue, let curPlID = currentTrack?.playlistID, !curPlID.isEmpty, curPlID != "library", !libIDs.isEmpty,
           let pl = playlists.first(where: { $0.i == curPlID }) {
            let plSet = Set(pl.t)
            if libIDs.allSatisfy({ plSet.contains($0) }) { return pl.n }
        }

        // 2. Verify album match: ALL upcoming tracks (and current track if present) must share the exact same non-empty album
        if !libIDs.isEmpty {
            let albums = libIDs.compactMap { tracks[$0]?.al.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if albums.count == libIDs.count, let firstAl = albums.first {
                let normFirst = firstAl.lowercased()
                let upcomingSameAlbum = albums.allSatisfy { $0.lowercased() == normFirst }
                let curMatches = currentTrack.map { $0.album.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normFirst } ?? true
                if upcomingSameAlbum && curMatches { return firstAl }
            }
        }

        // 3. If Music.app explicitly reported a non-empty `From <X>` with no manual queue override and we have catalog-only upcoming tracks
        if !hasManualQueue && !nativeSource.isEmpty && libIDs.isEmpty {
            return nativeSource
        }
        return ""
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

    /// Reads Music.app's real `Continue Playing` queue: Priority 1 = native DACP HTTP (~3ms, works hidden with drawer closed);
    /// Priority 2 = sanctioned Accessibility fallback when DACP Remote isn't paired yet. Skipped while Conductor owns a custom queue.
    func syncQueueFromMusic(ensureOpen: Bool = false) async {
        guard !isDemoMode, !queueConducting, music.isRunning() else { return }

        if dacp.isPaired {
            if let snap = await Task.detached(operation: { self.dacp.readQueue(span: 100) }).value {
                lastQueuePollAt = Date()
                refreshDACPStatus()
                guard !queueConducting else { return }
                let curTrack = snapshot.track
                let curKey = curTrack.map { "\($0.playlistID.isEmpty ? "library" : $0.playlistID)|\($0.id)" } ?? ""
                var ids: [String] = []
                var cids: [String] = []
                if !curKey.isEmpty {
                    ids.append(curKey)
                    cids.append("cur")
                }
                for item in snap.upcoming {
                    if let pid = item.persistentID, tracks[pid] != nil {
                        ids.append("library|\(pid)")
                        cids.append("dacp:\(item.index)")
                    } else if let tid = matchLibraryTrack(title: item.title, artist: item.artist) {
                        ids.append("library|\(tid)")
                        cids.append("dacp:\(item.index)")
                    } else {
                        let ck = "cat|dacp-\(item.itemID > 0 ? String(item.itemID) : Gzip.fnv1aHex(item.title.lowercased() + "|" + item.artist.lowercased()))"
                        if catalogMeta[ck] == nil {
                            catalogMeta[ck] = CatalogMeta(id: ck, n: item.title, a: item.artist, al: item.album, d: item.durationSec, art: "", url: "", genre: nil, preview: nil)
                        }
                        ids.append(ck)
                        cids.append("dacp:\(item.index)")
                    }
                }
                let upcoming = curKey.isEmpty ? ids : Array(ids.dropFirst())
                let label = computeQueueLabel(nativeSource: snap.sourceLabel, hasManualQueue: snap.hasManualQueue, upcomingIDs: upcoming, currentTrack: curTrack, explicitContext: snap.hasManualQueue ? "" : queueContextLabel)
                let newQueue: PlayQueue? = ids.isEmpty ? nil : PlayQueue(label: label, ids: ids, cids: cids, index: 0, active: true)
                if newQueue != queue {
                    queue = newQueue
                    qVer &+= 1
                    pushState(force: true, includeQueue: true)
                }
                return
            }
        }

        let native = await Task.detached { self.music.readContinuePlayingQueue(ensureOpen: ensureOpen) }.value
        lastQueuePollAt = Date()
        guard !queueConducting, let native else { return }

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
        let upcoming = curKey.isEmpty ? ids : Array(ids.dropFirst())
        let label = computeQueueLabel(nativeSource: native.sourceLabel, hasManualQueue: native.hasManualQueue, upcomingIDs: upcoming, currentTrack: curTrack, explicitContext: native.hasManualQueue ? "" : queueContextLabel)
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
        let wasRunning = musicRunning
        musicRunning = music.isRunning()
        musicWasRunning = musicRunning
        if musicRunning && !wasRunning { syncDSPEngine() }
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
        let prevPos = snapshot.position
        let prevShuffle = snapshot.shuffle
        applyGraceWindows(&snap)
        let now = Date()

        // Conductor: detect end-of-track (Stopped or tail <= 0.25s) and yield if user picked a different track on Mac.
        if queueConducting {
            if snap.state == .playing { conductorWasPlaying = true }
            else if snap.state == .paused { conductorWasPlaying = false }
            let curIDCheck = snap.track?.id ?? ""
            if !curIDCheck.isEmpty && !conductorExpectedTrackID.isEmpty && curIDCheck != conductorExpectedTrackID && now >= conductorTransitionGrace {
                queueConducting = false; conductorExpectedTrackID = ""; queueContextLabel = ""; preShuffleUpcoming = nil
            } else if snap.state == .stopped && conductorWasPlaying && now >= conductorAdvanceLock && now >= stateGrace {
                advanceConductor(direction: 1)
                return 0.5
            } else if snap.state == .playing, let tr = snap.track, tr.duration > 5, (tr.duration - snap.position) <= 0.25, now >= conductorAdvanceLock {
                advanceConductor(direction: 1)
                return 0.5
            }
        }

        // Guard against Music.app crossfade/AutoMix reporting the outgoing track's end-position for 1 poll on track change.
        if let cur = snap.track, !prevTrackID.isEmpty, cur.id != prevTrackID, prevPos > 15, snap.position > 15 {
            snap.position = 0
            capturedPosTsMs = now.timeIntervalSince1970 * 1000.0
            schedulePosCalibration()
        }

        if now >= seekGrace { posTimestampMs = capturedPosTsMs }
        playbackRate = snap.state == .playing ? 1.0 : 0.0
        if let tid = snap.track?.id, let sid = tracks[tid]?.sid, !sid.isEmpty { currentStoreID = sid }

        if let meta = activePreview, let cur = snap.track,
           cur.artist.isEmpty && (cur.name.hasSuffix(".m4a") || cur.name.contains("mzaf_")) {
            snap.track = Track(id: meta.id, playlistID: "cat", name: meta.n, artist: meta.a, album: meta.al, albumArtist: meta.a, genre: meta.genre ?? "", duration: cur.duration > 0 ? cur.duration : 30, trackNumber: 1, discNumber: 1, favorited: cur.favorited)
        } else if snap.state == .stopped && (queue?.active != true) {
            activePreview = nil
        }

        // Sync live favorite flips performed directly inside Music.app on the Mac
        if let cur = snap.track, let existing = tracks[cur.id], existing.fav != cur.favorited, now >= stateGrace, now >= favGrace {
            applyFavoriteDelta(trackID: cur.id, favorited: cur.favorited)
        }

        var nextDelay: TimeInterval = snap.state == .playing ? 2.0 : (clientCount > 0 ? 4.5 : (musicRunning ? 15.0 : 30.0))
        if queueConducting && snap.state == .playing, let tr = snap.track, tr.duration > 5 {
            let rem = tr.duration - snap.position
            if rem <= 1.4 { nextDelay = 0.16 }
            else if rem <= 4.5 { nextDelay = 0.38 }
        }
        snapshot = snap
        if now.timeIntervalSince(lastNetRefresh) > 20 { lastNetRefresh = now; refreshNetworkEndpoints() }
        let curID = snap.track?.id ?? ""
        if curID != lastArtworkID { lastArtworkID = curID; prefetchArtwork() }
        if let t = snap.track {
            if t.id != currentLyricsTrackID { prefetchLyrics(for: t) }
        } else if !currentLyricsTrackID.isEmpty {
            clearLyricsState(broadcast: true)
        }
        if let t = snap.track, t.id != lastAutoEQTrackID {
            lastAutoEQTrackID = t.id; eqManualOverrideID = ""
            if eqAutoEnabled { Task { [weak self] in await self?.runSmartAutoEQ(for: t) } }
        }
        // Keep queue 1:1 synced with Music.app whenever native (non-conducting) track/shuffle changes or every 6s when clients are connected.
        if dacp.isPaired && !dacp.isConnected && musicRunning {
            Task.detached(priority: .utility) { [dacp = self.dacp] in _ = dacp.connect(force: false) }
        }
        if !queueConducting && musicRunning && (curID != prevTrackID || snap.shuffle != prevShuffle || (clientCount > 0 && now.timeIntervalSince(lastQueuePollAt) > 6.0) || queue == nil) {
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

    /// Single-frame WS boot bundle: state + queue + libVer + cached AirPlay + stream permission + EQ + DJ + live lyrics.
    func initJSON() -> String {
        let permOK = AudioStreamer.hasPermission() || CoreAudioTap.shared.isLive || isDemoMode
        let st = stateJSON(includeQueue: true)
        let ap = airPlayJSON()
        let eqMeta = eqJSON(includeProfiles: false)
        let dj = djJSON()
        let pinPart = dacpPairingPIN.map { ",\"pin\":\"\($0)\"" } ?? ""
        let dacpInfo = "{\"paired\":\(dacpPaired ? "true" : "false"),\"connected\":\(dacpConnected ? "true" : "false")\(pinPart)}"
        return "{\"t\":\"init\",\"libVer\":\"\(libVer)\",\"eqVer\":\"v42\",\"state\":\(st),\"airplay\":\(ap),\"stream\":{\"permissionOK\":\(permOK ? "true" : "false"),\"lossless\":true},\"eq\":\(eqMeta),\"dj\":\(dj),\"dacp\":\(dacpInfo),\"lyrics\":\(currentLyricsJSON)}"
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
                "eqReason": eq.autoReason, "autoMix": autoMixMode, "lastTransition": lastTransitionMode, "crossfadeSec": crossfadeSec,
                "dspLive": dspEngineLive, "dacpPaired": dacpPaired, "dacpConnected": dacpConnected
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
        guard clientCount > 0 else { return }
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
            let demoIDs: [String]
            let startKey: String
            let idx: Int
            if finalIDs.count == 1 && !isShufflePl && cleanCtx == nil, let existing = queue, existing.active {
                // Single track play: preserve remaining queue after playing this track!
                let preserved = Array(existing.ids.dropFirst(existing.index + 1)).filter { $0 != key }
                demoIDs = [key] + preserved
                startKey = key
                idx = 0
            } else {
                demoIDs = isShufflePl ? finalIDs.shuffled() : finalIDs
                startKey = isShufflePl ? (demoIDs.first ?? key) : key
                idx = max(0, demoIDs.firstIndex(of: startKey) ?? 0)
            }
            let up = Array(demoIDs.dropFirst(idx + 1))
            let tr = trackFromKey(startKey)
            let vLabel = computeQueueLabel(upcomingIDs: up, currentTrack: tr, explicitContext: label)
            queue = PlayQueue(label: vLabel, ids: demoIDs, cids: demoIDs, index: idx, active: true)
            qVer &+= 1
            snapshot.state = .playing; snapshot.position = 0; snapshot.shuffle = isShufflePl
            posTimestampMs = Date().timeIntervalSince1970 * 1000.0; playbackRate = 1.0
            if let tr { snapshot.track = tr; prefetchLyrics(for: tr) }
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

        // Playlists: native Music.app playback (zero L101 popups, 1:1 native Continue Playing mirror + DACP mutations).
        if let ctx = cleanCtx, ctx.hasPrefix("pl:") {
            let pid = String(ctx.dropFirst(3))
            if playlists.contains(where: { $0.i == pid }) {
                queueConducting = false
                conductorExpectedTrackID = ""
                preShuffleUpcoming = nil
                let isFirstOrShuffle = isShufflePl || (finalIDs.first == key)
                let (_, tid) = splitKey(key)
                let useAXOpen = !dacp.isConnected
                Task { [weak self] in
                    guard let self else { return }
                    await Task.detached { [music = self.music] in
                        music.ensureRunning()
                        _ = music.clearManualQueueOnly()
                        if isFirstOrShuffle {
                            try? music.playPlaylist(id: pid, shuffled: isShufflePl)
                        } else {
                            try? music.setShuffle(false)
                            try? music.playTrack(id: tid, inPlaylist: pid, once: false)
                        }
                    }.value
                    self.needsFullPoll = true
                    self.wakePoll(full: true)
                    self.schedulePosCalibration()
                    self.scheduleQueueSync(ensureOpen: useAXOpen, delaysMs: [250, 900, 1800])
                    try? await Task.sleep(nanoseconds: 900_000_000)
                    self.needsFullPoll = true
                    self.wakePoll(full: true)
                }
                return
            }
        }

        // Full Library context when DACP Remote is paired: play natively in Music.app so Continue Playing stays native & draggable.
        if cleanCtx == "library" && !isShufflePl && dacp.isPaired {
            queueConducting = false
            conductorExpectedTrackID = ""
            preShuffleUpcoming = nil
            let (_, tid) = splitKey(key)
            Task { [weak self] in
                guard let self else { return }
                await Task.detached { [music = self.music, dacp = self.dacp, op = self.queueOp] in
                    music.ensureRunning()
                    guard op.isCurrent(myGen) else { return }
                    if !dacp.clearUpcoming() { _ = music.clearNativeQueue() }
                    try? music.setShuffle(false)
                    try? music.playTrack(id: tid, inPlaylist: "library", once: false)
                }.value
                guard self.queueOp.isCurrent(myGen) else { return }
                self.needsFullPoll = true
                self.wakePoll(full: true)
                self.schedulePosCalibration()
                self.scheduleQueueSync(ensureOpen: false, delaysMs: [280, 900])
            }
            return
        }

        // Multi-track Albums / Artists / Shuffled selections: instant zero-popup Sonoris Conductor (`playTrack(..., once: true)`).
        let now = Date()
        if finalIDs.count > 1 {
            let ordered: [String]
            let startIdx: Int
            if isShufflePl {
                ordered = finalIDs.shuffled()
                startIdx = 0
            } else {
                ordered = finalIDs
                startIdx = max(0, finalIDs.firstIndex(of: key) ?? 0)
            }
            let startKey = ordered[startIdx]
            let upcoming = Array(ordered.dropFirst(startIdx + 1))
            let startTrack = trackFromKey(startKey)
            let verifiedLabel = computeQueueLabel(upcomingIDs: upcoming, currentTrack: startTrack, explicitContext: label)
            queueConducting = true
            conductorWasPlaying = true
            preShuffleUpcoming = nil
            queue = PlayQueue(label: verifiedLabel, ids: ordered, cids: ordered, index: startIdx, active: true)
            qVer &+= 1
            snapshot.state = .playing; snapshot.position = 0; snapshot.shuffle = isShufflePl
            posTimestampMs = now.timeIntervalSince1970 * 1000.0; playbackRate = 1.0
            if let tr = startTrack {
                snapshot.track = tr; optTrack = tr; trackGrace = now.addingTimeInterval(2.4)
                conductorExpectedTrackID = tr.id; conductorTransitionGrace = now.addingTimeInterval(3.5)
                prefetchLyrics(for: tr)
            }
            pushState(force: true, includeQueue: true)
            let (pl, id) = splitKey(startKey)
            Task { [weak self] in
                guard let self else { return }
                await Task.detached { [music = self.music, dacp = self.dacp, op = self.queueOp] in
                    music.ensureRunning()
                    guard op.isCurrent(myGen) else { return }
                    if !dacp.clearUpcoming() { _ = music.clearNativeQueue() }
                    try? music.setShuffle(false)
                    try? music.playTrack(id: id, inPlaylist: pl, once: true)
                }.value
                guard self.queueOp.isCurrent(myGen) else { return }
                self.needsFullPoll = true
                self.wakePoll(full: true)
                self.schedulePosCalibration()
            }
            return
        }

        // Single track (e.g. Search or standalone pick): NEVER clear or replace the user's queue!
        // Plays this song immediately via `once: true` and seamlessly continues right into the preserved queue.
        let preserved = queue.map { Array($0.ids.dropFirst($0.index + 1)).filter { $0 != key } } ?? []
        let ordered = [key] + preserved
        let startTrack = trackFromKey(key)
        let verifiedLabel = computeQueueLabel(upcomingIDs: preserved, currentTrack: startTrack, explicitContext: queue?.label ?? "")
        queueConducting = !preserved.isEmpty
        conductorWasPlaying = true
        preShuffleUpcoming = nil
        queue = PlayQueue(label: verifiedLabel, ids: ordered, cids: ordered, index: 0, active: true)
        qVer &+= 1
        snapshot.state = .playing; snapshot.position = 0
        posTimestampMs = now.timeIntervalSince1970 * 1000.0; playbackRate = 1.0
        if let tr = startTrack {
            snapshot.track = tr; optTrack = tr; trackGrace = now.addingTimeInterval(2.4)
            conductorExpectedTrackID = tr.id; conductorTransitionGrace = now.addingTimeInterval(3.5)
            prefetchLyrics(for: tr)
        }
        pushState(force: true, includeQueue: true)
        let (pl, id) = splitKey(key)
        Task { [weak self] in
            guard let self else { return }
            await Task.detached { [music = self.music, dacp = self.dacp, op = self.queueOp] in
                music.ensureRunning()
                guard op.isCurrent(myGen) else { return }
                if !dacp.clearUpcoming() { _ = music.clearNativeQueue() }
                try? music.setShuffle(false)
                try? music.playTrack(id: id, inPlaylist: pl, once: true)
            }.value
            guard self.queueOp.isCurrent(myGen) else { return }
            self.needsFullPoll = true
            self.wakePoll(full: true)
            self.schedulePosCalibration()
        }
    }

    /// Transitions smoothly from native Music.app mirror to Zero-Popup Conductor without interrupting current playback.
    private func engageConductorFromCurrentQueue() {
        guard !queueConducting else { return }
        let now = Date()
        queueConducting = true
        conductorExpectedTrackID = snapshot.track?.id ?? ""
        conductorTransitionGrace = now.addingTimeInterval(2.2)
        conductorWasPlaying = snapshot.state == .playing
        if queue == nil, let tr = snapshot.track {
            let curKey = "\(tr.playlistID.isEmpty ? "library" : tr.playlistID)|\(tr.id)"
            queue = PlayQueue(label: "", ids: [curKey], cids: [curKey], index: 0, active: true)
        }
        // Silently clear Music.app's Continue Playing queue (DACP clear first, AX Clear fallback; current song keeps playing uninterrupted).
        if !isDemoMode {
            Task.detached { [music = self.music, dacp = self.dacp] in
                if !dacp.clearUpcoming() { _ = music.clearNativeQueue() }
            }
        }
    }

    /// Advances or jumps the Zero-Popup Conductor to the exact target index via pure AppleScript `playTrack(..., once: true)`.
    private func advanceConductor(direction: Int) {
        guard var q = queue, q.active, !q.ids.isEmpty else {
            queueConducting = false; conductorWasPlaying = false
            snapshot.state = .stopped; snapshot.track = nil; snapshot.position = 0
            clearLyricsState(broadcast: true); pushState(force: true, includeQueue: true)
            return
        }
        if direction > 0 && snapshot.repeat == .one {
            advanceConductor(toIndex: q.index)
            return
        }
        var nextIdx = q.index + direction
        if nextIdx >= q.ids.count {
            if snapshot.repeat == .all { nextIdx = 0 }
            else {
                // Clean end of queue
                queueConducting = false; conductorWasPlaying = false; conductorExpectedTrackID = ""
                q.ids = []; q.cids = []; q.index = 0; q.active = false; q.label = ""
                queue = nil; qVer &+= 1
                snapshot.state = .stopped; snapshot.track = nil; snapshot.position = 0; playbackRate = 0
                clearLyricsState(broadcast: true)
                pushState(force: true, includeQueue: true)
                return
            }
        } else if nextIdx < 0 {
            nextIdx = 0
        }
        advanceConductor(toIndex: nextIdx)
    }

    private func advanceConductor(toIndex targetIdx: Int) {
        guard var q = queue, q.active, q.ids.indices.contains(targetIdx) else { return }
        let now = Date()
        conductorAdvanceLock = now.addingTimeInterval(1.6)
        conductorTransitionGrace = now.addingTimeInterval(3.2)
        conductorWasPlaying = true
        q.index = targetIdx
        let key = q.ids[targetIdx]
        let tr = trackFromKey(key)
        let upcoming = Array(q.ids.dropFirst(targetIdx + 1))
        q.label = computeQueueLabel(upcomingIDs: upcoming, currentTrack: tr, explicitContext: q.label)
        queue = q
        qVer &+= 1
        optState = .playing; stateGrace = now.addingTimeInterval(1.8)
        optPos = 0; seekGrace = now.addingTimeInterval(1.4)
        snapshot.state = .playing; snapshot.position = 0
        posTimestampMs = now.timeIntervalSince1970 * 1000.0; playbackRate = 1.0
        if let tr {
            snapshot.track = tr; optTrack = tr; trackGrace = now.addingTimeInterval(2.4)
            conductorExpectedTrackID = tr.id
            prefetchLyrics(for: tr)
        }
        pushState(force: true, includeQueue: true)
        if !isDemoMode {
            let (pl, id) = splitKey(key)
            if key.hasPrefix("cat|"), let cat = catalogMeta[key], !cat.url.isEmpty {
                Task.detached { [music = self.music] in _ = music.performCatalogAction(url: cat.url, trackName: cat.n, action: .play) }
            } else {
                Task { [weak self] in
                    guard let self else { return }
                    await Task.detached { [music = self.music] in
                        music.ensureRunning()
                        try? music.playTrack(id: id, inPlaylist: pl, once: true)
                    }.value
                    self.needsFullPoll = true
                    self.wakePoll(full: true)
                    self.schedulePosCalibration()
                }
            }
        }
    }

    /// Jumps to any upcoming row in the queue (DACP native `playnow` when paired, silent AX fallback, or Conductor when active).
    func queueJump(index: Int?, key: String, cid: String? = nil) {
        queueOp.bump()
        if isDemoMode || queueConducting {
            guard let q = queue, q.active, !q.ids.isEmpty else { play(key: key, label: "", ids: [key]); return }
            let targetIdx = (index.flatMap { q.ids.indices.contains($0) && q.ids[$0] == key ? $0 : nil })
                ?? q.ids.firstIndex(of: key) ?? 0
            if isDemoMode {
                var mq = q; mq.index = targetIdx; queue = mq; qVer &+= 1
                snapshot.state = .playing; snapshot.position = 0
                posTimestampMs = Date().timeIntervalSince1970 * 1000.0; playbackRate = 1.0
                if let tr = trackFromKey(mq.ids[targetIdx]) { snapshot.track = tr; prefetchLyrics(for: tr) }
                pushState(force: true, includeQueue: true)
            } else {
                advanceConductor(toIndex: targetIdx)
            }
            return
        }
        let upcomingIdx: Int? = {
            if let cid, cid.hasPrefix("dacp:"), let n = Int(cid.dropFirst(5)) { return n }
            if let cid, cid.hasPrefix("ax:"), let n = Int(cid.dropFirst(3)) { return n }
            if let q = queue, let i = index, i > q.index { return i - q.index - 1 }
            if let q = queue, let i = q.ids.firstIndex(of: key), i > q.index { return i - q.index - 1 }
            return nil
        }()
        if let upcomingIdx, upcomingIdx >= 0 {
            let now = Date()
            optState = .playing; stateGrace = now.addingTimeInterval(1.4)
            optPos = 0; seekGrace = now.addingTimeInterval(1.2)
            snapshot.position = 0; posTimestampMs = now.timeIntervalSince1970 * 1000.0
            if let tr = trackFromKey(key) { snapshot.track = tr; optTrack = tr; trackGrace = now.addingTimeInterval(1.8); prefetchLyrics(for: tr) }
            pushState(force: true, includeQueue: false)
            Task { [weak self] in
                guard let self else { return }
                let didDACP = await Task.detached { [dacp = self.dacp] in dacp.jumpToItem(upcomingIndex: upcomingIdx) }.value
                if !didDACP {
                    await Task.detached { [music = self.music] in _ = music.jumpNativeQueueRow(at: upcomingIdx) }.value
                }
                self.needsFullPoll = true
                self.wakePoll(full: true)
                self.schedulePosCalibration()
                self.scheduleQueueSync(ensureOpen: !didDACP, delaysMs: [240, 750])
            }
        } else {
            play(key: key, label: queueContextLabel, ids: [key])
        }
    }

    /// Inserts a track into Up Next instantly with ZERO L101 popup menus.
    /// If the track is already in Music.app's native Continue Playing queue and DACP is paired, moves it natively in-place!
    func queueInsert(_ key: String, next: Bool, catalog: CatalogMeta? = nil) {
        queueOp.bump()
        if let catalog, key.hasPrefix("cat|") { catalogMeta[key] = catalog }
        if !isDemoMode && key.hasPrefix("cat|"), let cat = catalog ?? catalogMeta[key], !cat.url.isEmpty, !queueConducting {
            let act: CatalogAction = next ? .playNext : .addToQueue
            let useAXOpen = !dacp.isConnected
            Task { [weak self] in
                guard let self else { return }
                await Task.detached { [music = self.music] in _ = music.performCatalogAction(url: cat.url, trackName: cat.n, action: act) }.value
                self.scheduleQueueSync(ensureOpen: useAXOpen, delaysMs: [250, 850])
            }
            return
        }
        // Smart DACP path: if track is already in native upcoming queue, move it natively inside Music.app!
        if !isDemoMode && !queueConducting && dacp.isPaired, let q = queue, q.active {
            let (_, targetTID) = splitKey(key)
            if let ex = q.ids.firstIndex(where: { $0 == key || (!targetTID.isEmpty && splitKey($0).id == targetTID) }), ex > q.index {
                let targetIdx = next ? (q.index + 1) : (q.ids.count - 1)
                if ex != targetIdx {
                    queueReorder(from: ex, to: targetIdx)
                }
                return
            }
        }
        if isDemoMode { syncDemoPosition() }
        if !isDemoMode { engageConductorFromCurrentQueue() }
        guard var q = queue, q.active else { play(key: key, label: "", ids: [key], catalog: catalog); return }
        if let ex = q.ids.firstIndex(of: key) {
            if ex == q.index { return }
            q.ids.remove(at: ex); if q.cids.indices.contains(ex) { q.cids.remove(at: ex) }
            if ex < q.index { q.index -= 1 }
        }
        let pos = next ? min(q.index + 1, q.ids.count) : q.ids.count
        q.ids.insert(key, at: pos); q.cids.insert(key, at: min(pos, q.cids.count))
        let upcoming = Array(q.ids.dropFirst(q.index + 1))
        q.label = computeQueueLabel(upcomingIDs: upcoming, currentTrack: snapshot.track, explicitContext: q.label)
        queue = q; qVer &+= 1; pushState(force: true, includeQueue: true)
    }

    /// Removes a track from Up Next cleanly: native DACP `remove` when paired (zero AX, works hidden), AX fallback, or Conductor.
    func queueRemove(_ key: String, cid: String? = nil) {
        let myGen = queueOp.bump()
        if isDemoMode || queueConducting {
            if isDemoMode { syncDemoPosition() }
            guard var q = queue, q.active, let ex = q.ids.firstIndex(of: key), ex != q.index else { return }
            q.ids.remove(at: ex); if q.cids.indices.contains(ex) { q.cids.remove(at: ex) }
            if ex < q.index { q.index -= 1 }
            let upcoming = Array(q.ids.dropFirst(q.index + 1))
            q.label = computeQueueLabel(upcomingIDs: upcoming, currentTrack: snapshot.track, explicitContext: q.label)
            queue = q; qVer &+= 1; pushState(force: true, includeQueue: true)
            return
        }
        let upcomingIdx: Int? = {
            if let cid, cid.hasPrefix("dacp:"), let n = Int(cid.dropFirst(5)) { return n }
            if let cid, cid.hasPrefix("ax:"), let n = Int(cid.dropFirst(3)) { return n }
            guard let q = queue, let i = q.ids.firstIndex(of: key), i > q.index else { return nil }
            return i - q.index - 1
        }()
        if let upcomingIdx, upcomingIdx >= 0 {
            // Optimistic local removal so UI responds instantly
            if var q = queue, q.active, q.ids.indices.contains(q.index + 1 + upcomingIdx) {
                let rmAt = q.index + 1 + upcomingIdx
                q.ids.remove(at: rmAt); if q.cids.indices.contains(rmAt) { q.cids.remove(at: rmAt) }
                q.label = computeQueueLabel(upcomingIDs: Array(q.ids.dropFirst(q.index + 1)), currentTrack: snapshot.track, explicitContext: q.label)
                queue = q; qVer &+= 1; pushState(force: true, includeQueue: true)
            }
            Task { [weak self] in
                guard let self else { return }
                let didDACP = await Task.detached { [dacp = self.dacp] in dacp.removeItem(upcomingIndex: upcomingIdx) }.value
                guard self.queueOp.isCurrent(myGen) else { return }
                if didDACP {
                    // Removing index 0 invalidates Music.app's pre-buffered next track (~600ms settle); index >= 1 settles in ~150ms.
                    self.scheduleQueueSync(ensureOpen: false, delaysMs: upcomingIdx == 0 ? [850, 1600] : [300, 900])
                    return
                }
                let removed = await Task.detached { [music = self.music] in music.removeNativeQueueRow(at: upcomingIdx) }.value
                guard self.queueOp.isCurrent(myGen) else { return }
                if removed {
                    await self.syncQueueFromMusic(ensureOpen: true)
                } else {
                    self.engageConductorFromCurrentQueue()
                }
            }
        }
    }

    /// True native in-place drag reorder directly inside Music.app's Continue Playing queue via DACP (~0.9 ms, works hidden, zero popups).
    /// Falls back cleanly to zero-popup Conductor only if DACP Remote isn't paired or Conductor already owns the queue.
    func queueReorder(from: Int, to: Int, cid: String? = nil, afterCid: String? = nil) {
        let myGen = queueOp.bump()
        guard var q = queue, q.active, q.ids.indices.contains(from), q.ids.indices.contains(to), from != to, from != q.index else { return }
        if isDemoMode { syncDemoPosition() }

        let useNativeDACP = !isDemoMode && !queueConducting && dacp.isPaired && from > q.index && to > q.index
        let fromUp = from - q.index - 1
        let toUp = to - q.index - 1

        if !isDemoMode && !useNativeDACP {
            engageConductorFromCurrentQueue()
            if let curQ = queue { q = curQ }
            guard q.ids.indices.contains(from), q.ids.indices.contains(to), from != q.index else { return }
        }

        let item = q.ids.remove(at: from); q.ids.insert(item, at: to)
        if q.cids.indices.contains(from) { let c = q.cids.remove(at: from); q.cids.insert(c, at: min(to, q.cids.count)) }
        if from < q.index && to >= q.index { q.index -= 1 } else if from > q.index && to <= q.index { q.index += 1 }
        if useNativeDACP {
            // Re-index upcoming dacp:N cids immediately so rapid back-to-back drags/removes stay accurate before next sync
            for i in (q.index + 1)..<q.ids.count {
                if q.cids.indices.contains(i) { q.cids[i] = "dacp:\(i - q.index - 1)" }
            }
        }
        let upcoming = Array(q.ids.dropFirst(q.index + 1))
        q.label = computeQueueLabel(upcomingIDs: upcoming, currentTrack: snapshot.track, explicitContext: q.label)
        queue = q; qVer &+= 1; pushState(force: true, includeQueue: true)

        if useNativeDACP {
            Task { [weak self] in
                guard let self else { return }
                let ok = await Task.detached { [dacp = self.dacp] in
                    dacp.moveItem(fromUpcoming: fromUp, toUpcoming: toUp)
                }.value
                guard self.queueOp.isCurrent(myGen) else { return }
                if ok {
                    self.scheduleQueueSync(ensureOpen: false, delaysMs: [240, 700])
                } else {
                    self.engageConductorFromCurrentQueue()
                }
            }
        }
    }

    func clearQueue() {
        queueOp.bump()
        queueContextLabel = ""
        preShuffleUpcoming = nil
        if isDemoMode { syncDemoPosition() }
        if let q = queue, q.active, q.ids.indices.contains(q.index), snapshot.track != nil {
            let curCID = q.cids.indices.contains(q.index) ? [q.cids[q.index]] : ["cur"]
            queue = PlayQueue(label: "", ids: [q.ids[q.index]], cids: curCID, index: 0, active: true)
        } else {
            queue = nil
            queueConducting = false
        }
        qVer &+= 1; pushState(force: true, includeQueue: true)
        if !isDemoMode {
            Task { [weak self] in
                guard let self else { return }
                let didDACP = await Task.detached { [dacp = self.dacp] in dacp.clearUpcoming() }.value
                if !didDACP {
                    await Task.detached { [music = self.music] in _ = music.clearNativeQueue() }.value
                }
                if !self.queueConducting { await self.syncQueueFromMusic(ensureOpen: !didDACP) }
            }
        }
    }

    /// Restores upcoming tracks after a Clear Queue Undo instantly with ZERO L101 popups and WITHOUT restarting the current song.
    func restoreQueue(ids: [String], label: String) {
        queueOp.bump()
        let curKey = snapshot.track.map { "\($0.playlistID.isEmpty ? "library" : $0.playlistID)|\($0.id)" } ?? ""
        let upcoming = ids.filter { !$0.isEmpty && $0 != curKey }
        if isDemoMode { syncDemoPosition() }
        else if !upcoming.isEmpty { engageConductorFromCurrentQueue() }
        let finalIDs = curKey.isEmpty ? upcoming : ([curKey] + upcoming)
        let verifiedLabel = computeQueueLabel(upcomingIDs: upcoming, currentTrack: snapshot.track, explicitContext: label)
        queue = finalIDs.isEmpty ? nil : PlayQueue(label: verifiedLabel, ids: finalIDs, cids: finalIDs, index: 0, active: true)
        qVer &+= 1
        pushState(force: true, includeQueue: true)
    }

    func autoMixJSON() -> String { "{\"mode\":\"\(autoMixMode)\",\"lastTransition\":\"\(lastTransitionMode)\",\"seconds\":\(crossfadeSec)}" }
    func setAutoMix(mode: String?, seconds: Int?) -> String {
        if let mode, ["off","crossfade","automix"].contains(mode) {
            autoMixMode = mode
            if mode == "crossfade" || mode == "automix" { lastTransitionMode = mode }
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
            let rawP = value ?? 0
            let p = rawP.isFinite ? max(0, rawP) : 0
            optPos = p; seekGrace = now.addingTimeInterval(1.0); snapshot.position = p
            posTimestampMs = now.timeIntervalSince1970 * 1000.0
            pushState(force: true)
            if !isDemoMode { Task.detached { [music] in try? music.seek(p) } }
        case "volume":
            if AudioStreamer.shared.activeClientCount > 0 { return }
            let rawV = value ?? 0
            let v = rawV.isFinite ? Int(max(0.0, min(100.0, rawV)).rounded()) : 0
            optVol = v; volGrace = now.addingTimeInterval(1.2); snapshot.volume = v; snapshot.mute = (v == 0)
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
            if !isDemoMode && !queueConducting {
                let useAXOpen = !dacp.isConnected
                Task { [weak self] in
                    guard let self else { return }
                    await Task.detached { [music = self.music] in try? music.setShuffle(s) }.value
                    self.needsFullPoll = true
                    self.wakePoll(full: true)
                    self.scheduleQueueSync(ensureOpen: useAXOpen, delaysMs: [300, 900])
                }
            } else if var q = queue, q.active, q.ids.count > q.index + 2 {
                let prefix = Array(q.ids[...q.index])
                let upcoming = Array(q.ids[(q.index + 1)...])
                var newUp: [String]
                if s {
                    if preShuffleUpcoming == nil { preShuffleUpcoming = upcoming }
                    newUp = upcoming.shuffled()
                } else if let saved = preShuffleUpcoming {
                    let upSet = Set(upcoming)
                    newUp = saved.filter { upSet.contains($0) } + upcoming.filter { !Set(saved).contains($0) }
                    preShuffleUpcoming = nil
                } else {
                    newUp = upcoming
                }
                q.ids = prefix + newUp; q.cids = q.ids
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
            optPos = 0; seekGrace = now.addingTimeInterval(1.0); snapshot.position = 0; posTimestampMs = now.timeIntervalSince1970 * 1000.0
            if isDemoMode {
                if var q = queue, q.active, q.index + 1 < q.ids.count {
                    q.index += 1; queue = q; qVer &+= 1
                    if let tr = trackFromKey(q.ids[q.index]) { snapshot.track = tr; snapshot.position = 0; posTimestampMs = now.timeIntervalSince1970 * 1000.0; playbackRate = snapshot.state == .playing ? 1.0 : 0.0; prefetchLyrics(for: tr) }
                    pushState(force: true, includeQueue: true)
                }
            } else if queueConducting {
                advanceConductor(direction: 1)
            } else {
                Task.detached { [music] in try? music.next() }
                schedulePosCalibration()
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
            } else if queueConducting {
                if let q = queue, q.index > 0 { advanceConductor(direction: -1) }
                else {
                    optPos = 0; seekGrace = now.addingTimeInterval(1.0); snapshot.position = 0; posTimestampMs = now.timeIntervalSince1970 * 1000.0
                    pushState(force: true)
                    Task.detached { [music] in try? music.seek(0) }
                }
            } else {
                optPos = 0; seekGrace = now.addingTimeInterval(1.0); snapshot.position = 0; posTimestampMs = now.timeIntervalSince1970 * 1000.0
                Task.detached { [music] in try? music.previous() }
                schedulePosCalibration()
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

    private func loadSavedParametricBands() {
        if let data = UserDefaults.standard.data(forKey: "sonorisParametricBands"),
           let decoded = try? JSONDecoder().decode([ParametricBand].self, from: data), !decoded.isEmpty {
            parametricBands = Array(decoded.prefix(16))
        } else {
            parametricBands = ParametricBand.from10Bands(eq.bands)
        }
    }

    private func saveParametricBands() {
        if let data = try? JSONEncoder().encode(parametricBands) {
            UserDefaults.standard.set(data, forKey: "sonorisParametricBands")
        }
    }

    /// Syncs current unified Studio Parametric EQ directly into native 32-bit float AudioDSPEngine (< 0.1 ms).
    private func syncDSPEngine() {
        let activeBands = parametricBands.isEmpty ? ParametricBand.from10Bands(eq.bands) : parametricBands
        AudioDSPEngine.shared.setEQ(enabled: eq.enabled, preampDB: eq.preamp, bands: activeBands)
        if !isDemoMode && musicRunning && AudioDSPEngine.shared.needsDSPProcessing {
            Task.detached(priority: .userInitiated) {
                _ = CoreAudioTap.shared.ensureStarted()
            }
        }
    }

    func eqJSON(includeProfiles: Bool = true) -> String {
        let res = resolvedEQTarget()
        let activeP = parametricBands.isEmpty ? ParametricBand.from10Bands(eq.bands) : parametricBands
        let paramArr: [[String: Any]] = activeP.map { b in
            ["freq": b.freq, "gain": b.gain, "q": b.q, "type": b.type.rawValue, "enabled": b.enabled]
        }
        var d: [String: Any] = [
            "enabled": eq.enabled, "preamp": eq.preamp, "bands": eq.bands,
            "preset": eq.preset, "profileName": eq.profileName,
            "autoEQ": eqAutoEnabled, "autoReason": eq.autoReason,
            "outputTarget": eqOutputTarget.rawValue, "resolvedTarget": res.rawValue,
            "deviceTargets": deviceEQTargets,
            "eqMode": "parametric",
            "parametric": paramArr,
            "dspEngine": dspEngineLive ? "native" : "music"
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
        if CoreAudioTap.shared.isLive {
            dspEngineLive = true
            syncDSPEngine()
            return
        }
        if let r = await Task.detached(operation: { self.music.readEQ() }).value {
            eq.enabled = r.enabled; eq.preamp = r.preamp; eq.bands = r.bands
            if let m = EQCatalog.matchingProfile(preamp: r.preamp, bands: r.bands, target: resolvedEQTarget()) { eq.preset = m.id; eq.profileName = m.name }
            if eqMode != "parametric" { parametricBands = ParametricBand.from10Bands(eq.bands) }
            eqPrimed = true
            syncDSPEngine()
        }
    }

    func applyEQ(enabled: Bool? = nil, preamp: Double? = nil, band: (Int, Double)? = nil, profileID: String? = nil, autoEQ: Bool? = nil, fallbackID: String? = nil, outputTarget: String? = nil, deviceID: String? = nil, deviceTarget: String? = nil, action: String? = nil, eqMode newMode: String? = nil, parametric: [[String: Any]]? = nil) async {
        if let newMode, ["10band", "parametric"].contains(newMode) {
            eqMode = newMode
            if newMode == "parametric" && parametricBands.isEmpty {
                parametricBands = ParametricBand.from10Bands(eq.bands)
            }
        }
        if let parametric {
            let parsed: [ParametricBand] = parametric.prefix(16).compactMap { m in
                guard let f = (m["freq"] as? NSNumber)?.doubleValue,
                      let g = (m["gain"] as? NSNumber)?.doubleValue else { return nil }
                let q = (m["q"] as? NSNumber)?.doubleValue ?? 1.41
                let t = EQBandType(rawValue: (m["type"] as? String) ?? "peak") ?? .peak
                let en = (m["enabled"] as? NSNumber)?.boolValue ?? true
                return ParametricBand(freq: max(20, min(20_000, f)), gain: max(-15, min(15, g)), q: max(0.3, min(12, q)), type: t, enabled: en)
            }
            if !parsed.isEmpty {
                parametricBands = parsed
                saveParametricBands()
                eqMode = "parametric"
                eq.preset = "custom"; eq.profileName = "Parametric"
                eq.enabled = true
            }
        }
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
        let nativeLive = CoreAudioTap.shared.isLive
        if action == "flatten" {
            let flat = EQCatalog.profile(id: "reference-flat")!
            let comp = EQCatalog.composedParametric(profile: flat, target: resolvedEQTarget())
            eq.preset = "reference-flat"; eq.profileName = "Reference Flat"; eq.preamp = comp.preamp; eq.bands = comp.bands10; eq.autoReason = "Flattened"
            parametricBands = comp.parametric; saveParametricBands()
            if !isDemoMode && !nativeLive { Task.detached { [music] in try? music.writeManual(preamp: comp.preamp, bands: comp.bands10) } }
        } else if action == "rematch", let t = snapshot.track {
            eqManualOverrideID = ""; await runSmartAutoEQ(for: t); return
        }
        let target = resolvedEQTarget()
        if let pid = profileID ?? (recomputeProfile && eq.preset != "custom" ? eq.preset : nil), let p = EQCatalog.profile(id: pid) {
            let comp = EQCatalog.composedParametric(profile: p, target: target)
            eq.preset = p.id; eq.profileName = p.name; eq.preamp = comp.preamp; eq.bands = comp.bands10; eqActiveProfileID = p.id
            parametricBands = comp.parametric; saveParametricBands()
            if profileID != nil {
                eq.enabled = true
                eqManualOverrideID = snapshot.track?.id ?? ""
                eq.autoReason = "Manual: \(p.name) (\(target.shortLabel))"
            } else if recomputeProfile {
                let base = eq.autoReason.components(separatedBy: " · ").first ?? p.name
                eq.autoReason = "\(base) · \(target.shortLabel)"
            }
            if !isDemoMode && eq.enabled && !nativeLive {
                let pr = comp.preamp, bs = comp.bands10
                Task.detached { [music] in try? music.writeManual(preamp: pr, bands: bs); try? music.setEQEnabled(true, ensureManual: true) }
            }
        }
        if let rawPr = preamp {
            let pr = rawPr.isFinite ? max(-15.0, min(15.0, rawPr)) : 0.0
            eq.preamp = pr; eq.preset = "custom"; eq.profileName = "Custom"
            if !isDemoMode && !nativeLive { Task.detached { [music] in try? music.setEQBand(index: 0, value: pr) } }
        }
        if let (idx, rawV) = band, (1...10).contains(idx) {
            let v = rawV.isFinite ? max(-15.0, min(15.0, rawV)) : 0.0
            eq.bands[idx - 1] = v; eq.preset = "custom"; eq.profileName = "Custom"
            if parametricBands.count >= idx { parametricBands[idx - 1].gain = v; saveParametricBands() }
            if !isDemoMode && !nativeLive { Task.detached { [music] in try? music.setEQBand(index: idx, value: v) } }
        }
        if let en = enabled {
            eq.enabled = en
            if !isDemoMode && !nativeLive { let ensure = en && !eqPrimed; Task.detached { [music] in try? music.setEQEnabled(en, ensureManual: ensure) } }
        }
        syncDSPEngine()
        pushEQ(); pushState(force: true)
    }

    // MARK: - Live DJ Station, 30 Hz WS Telemetry & Beat Synth Controls

    func djJSON() -> String {
        let d = AudioDSPEngine.shared.djStateDict()
        return (try? JSONSerialization.data(withJSONObject: d)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    func pushDJState() {
        guard clientCount > 0 else { return }
        let msg = "{\"t\":\"dj\",\"dj\":\(djJSON())}"
        Task { await hub.broadcast(msg) }
    }

    private func updateDJMeterLoop() {
        let want = AudioDSPEngine.shared.isDJActive && clientCount > 0
        if want && djMeterTask == nil {
            djMeterTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 33_000_000) // 30 Hz smooth meters + live RGB columns!
                    guard let self, !Task.isCancelled else { break }
                    if self.clientCount == 0 || !AudioDSPEngine.shared.isDJActive { break }
                    AudioDSPEngine.shared.tickIdleClock(dt: 0.033)
                    if let frame = AudioDSPEngine.shared.popMeterTelemetryJSON() {
                        await self.hub.broadcast(frame)
                    }
                }
                await MainActor.run { [weak self] in self?.djMeterTask = nil }
            }
        } else if !want {
            djMeterTask?.cancel(); djMeterTask = nil
        }
    }

    func updateDJ(_ o: [String: Any]) {
        AudioDSPEngine.shared.updateDJ(o)
        updateDJMeterLoop()
        if !isDemoMode && AudioDSPEngine.shared.needsDSPProcessing {
            Task.detached(priority: .userInitiated) { _ = CoreAudioTap.shared.ensureStarted() }
        }
        if o["enabled"] != nil || o["hotCue"] != nil || o["deckBCue"] != nil || o["deckBAutoLoop"] != nil || o["deckBLoopScale"] != nil || o["deckBBeatJump"] != nil || o["deckBClear"] != nil || o["deckBSync"] != nil || o["deckBKeyLock"] != nil || o["deckBSlip"] != nil || o["deckBLoadLock"] != nil || o["seqPreset"] != nil || o["seqPlaying"] != nil || o["resetFX"] != nil || o["xfCurve"] != nil || o["isoMode"] != nil || o["pflSplit"] != nil || o["deckBPlaying"] != nil {
            pushDJState()
        }
    }

    func freezeDJLoop(beats: Int) -> String {
        let label = snapshot.track?.name ?? "Live Loop"
        let res = AudioDSPEngine.shared.freezeLoopToDeckB(beats: beats, label: label)
        pushDJState()
        return (try? JSONSerialization.data(withJSONObject: res)).flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false}"
    }

    func loadDJAudio(data: Data, filename: String, pad: Int?) async -> String {
        if !isDemoMode && musicRunning {
            Task.detached(priority: .userInitiated) { _ = CoreAudioTap.shared.ensureStarted() }
        }
        let res = await Task.detached(priority: .userInitiated) {
            AudioDSPEngine.shared.loadAudioFile(data: data, filename: filename, targetPad: pad)
        }.value
        pushDJState()
        return (try? JSONSerialization.data(withJSONObject: res)).flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false}"
    }

    func clearDJPad(_ pad: Int) -> String {
        AudioDSPEngine.shared.clearPadSample(pad)
        pushDJState()
        return "{\"ok\":true}"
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
        let comp = EQCatalog.composedParametric(profile: res.profile, target: target)
        eq.preset = res.profile.id; eq.profileName = res.profile.name; eq.preamp = comp.preamp
        eq.bands = comp.bands10; eq.autoReason = "\(res.reason) · \(target.shortLabel)"; eq.enabled = true; eqActiveProfileID = res.profile.id
        parametricBands = comp.parametric; saveParametricBands()
        syncDSPEngine()
        if !isDemoMode && !CoreAudioTap.shared.isLive {
            let pr = comp.preamp, bs = comp.bands10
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
                let preserved = queue.map { Array($0.ids.dropFirst($0.index + 1)).filter { $0 != key } } ?? []
                let ids = [key] + preserved
                queue = PlayQueue(label: computeQueueLabel(upcomingIDs: preserved, currentTrack: tr, explicitContext: queue?.label ?? ""), ids: ids, cids: ids, index: 0, active: true); qVer &+= 1; pushState(force: true, includeQueue: true)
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
        let hasUpcoming = (queue.map { $0.ids.count > $0.index + 1 } ?? false) && snapshot.track != nil
        let usePlayNextThenSkip = (mode == "play" && hasUpcoming && !queueConducting)
        let act: CatalogAction = (mode == "next" || usePlayNextThenSkip) ? .playNext : (mode == "later" ? .addToQueue : (mode == "add" ? .addToLibrary : .play))
        if mode == "play" {
            let tr = Track(id: meta.id, playlistID: "cat", name: meta.n, artist: meta.a, album: meta.al, albumArtist: meta.a, genre: meta.genre ?? "", duration: meta.d, trackNumber: 1, discNumber: 1, favorited: false)
            snapshot.track = tr; optTrack = tr; trackGrace = Date().addingTimeInterval(3.5)
            snapshot.state = .playing; optState = .playing; stateGrace = Date().addingTimeInterval(2.5)
            snapshot.position = 0; optPos = 0; seekGrace = Date().addingTimeInterval(2.0)
            currentStoreID = meta.id
            prefetchLyrics(for: tr)
            if queueConducting, var q = queue {
                let preserved = Array(q.ids.dropFirst(q.index + 1)).filter { $0 != key }
                q.ids = [key] + preserved; q.cids = q.ids; q.index = 0
                queue = q; qVer &+= 1
                conductorExpectedTrackID = ""
                conductorTransitionGrace = Date().addingTimeInterval(4.5)
            }
            pushState(force: true, includeQueue: queueConducting)
        }
        Task.detached { [music] in
            let ok = music.performCatalogAction(url: meta.url, trackName: meta.n, action: act)
            if usePlayNextThenSkip && ok {
                Thread.sleep(forTimeInterval: 0.42)
                try? music.next()
            }
        }
        if mode != "add" && !queueConducting { scheduleQueueSync(ensureOpen: !dacp.isConnected, delaysMs: [900, 1900]) }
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
        if let d = await Task.detached(priority: .userInitiated, operation: { try? Data(contentsOf: file) }).value {
            artCache.setObject(d as NSData, forKey: nsKey); return d
        }

        if isDemoMode {
            let tid = trackID == "__playlist__" ? (playlists.first { $0.i == playlist }?.t.first ?? trackID) : trackID
            if let s = Self.demoArtURLs[tid]?.replacingOccurrences(of: "600x600bb", with: "\(min(w, 600))x\(min(w, 600))bb"),
               let u = URL(string: s), let (bytes, _) = try? await URLSession.shared.data(from: u),
               let jpg = await Task.detached(priority: .userInitiated, operation: {
                   guard let j = Self.jpegThumbnail(from: bytes, maxDim: w) else { return nil as Data? }
                   try? j.write(to: file, options: .atomic)
                   return j
               }).value {
                artCache.setObject(jpg as NSData, forKey: nsKey); return jpg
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
        guard let bytes = raw,
              let jpg = await Task.detached(priority: .userInitiated, operation: { () -> Data? in
                  guard let j = Self.jpegThumbnail(from: bytes, maxDim: w) else { return nil }
                  try? j.write(to: file, options: .atomic)
                  return j
              }).value else {
            if !tracks.isEmpty || isDemoMode { negArtKeys.insert(cacheKey) }
            return nil
        }
        artCache.setObject(jpg as NSData, forKey: nsKey)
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
        let demoTarget = resolvedEQTarget()
        let popComp = EQCatalog.composedParametric(profile: pop, target: demoTarget)
        eq = EQState(enabled: true, preamp: popComp.preamp, bands: popComp.bands10, preset: pop.id, profileName: pop.name, autoEQ: true, autoReason: "Matched Pop · \(demoTarget.shortLabel)")
        parametricBands = popComp.parametric
        AudioDSPEngine.shared.loadDemoTrackToDeckB()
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
