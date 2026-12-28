import Foundation
import Darwin
import os
import FlyingFox
import FlyingSocks

/// Wraps FlyingFox's AsyncSocketPool to enable TCP_NODELAY on every socket so
/// 20ms audio frames and live WebSocket state/favorite deltas never stall on Nagle + Delayed ACK.
private final class NoDelaySocketPool<Base: AsyncSocketPool>: AsyncSocketPool, @unchecked Sendable {
    private let base: Base
    private let lock = NSLock()
    private var configured = Set<Int32>()

    init(base: Base) { self.base = base }
    func prepare() async throws { try await base.prepare() }
    func run() async throws { try await base.run() }

    private func needsNoDelay(_ fd: Int32) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let need = configured.insert(fd).inserted
        if configured.count > 256 { configured.removeAll(keepingCapacity: true); configured.insert(fd) }
        return need
    }

    func suspendSocket(_ socket: Socket, untilReadyFor events: Socket.Events) async throws {
        let fd = socket.file.rawValue
        if needsNoDelay(fd) {
            var one: Int32 = 1
            _ = Darwin.setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        try await base.suspendSocket(socket, untilReadyFor: events)
    }
}

final class RelayServer: @unchecked Sendable {
    private struct CachedAsset: Sendable {
        let raw: Data; let gzip: Data?; let etag: String; let contentType: String; let cacheControl: String
    }

    private var server: HTTPServer?
    private weak var core: RelayCore?
    private var fileCache: [String: CachedAsset] = [:]
    private let pairLimiter = OSAllocatedUnfairLock(initialState: [String: (fails: Int, until: CFAbsoluteTime)]())
    private let publicFiles: Set<String> = [
        "app.css", "app.js", "sw.js", "manifest.webmanifest",
        "icon-192.png", "icon-512.png", "icon-maskable-512.png", "apple-touch-icon.png", "favicon.png", "favicon.ico"
    ]

    private func loadAssets() {
        let root = [Bundle.main.resourceURL?.appendingPathComponent("Web"),
                    URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Web")]
            .compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("index.html").path) }
        guard let root else { return }
        for name in ["index.html"] + Array(publicFiles) {
            let url = root.appendingPathComponent(name)
            guard let raw = try? Data(contentsOf: url) else { continue }
            let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
            let ct = ["html":"text/html; charset=utf-8","js":"text/javascript; charset=utf-8","css":"text/css; charset=utf-8",
                      "png":"image/png","svg":"image/svg+xml","webmanifest":"application/manifest+json","ico":"image/x-icon"][ext] ?? "application/octet-stream"
            let cc = name == "index.html" ? "no-cache" : "public, max-age=604800"
            var h: UInt64 = 14695981039346656037
            raw.withUnsafeBytes { buf in
                for b in buf { h ^= UInt64(b); h = h &* 1099511628211 }
            }
            let etag = "\"\(String(format: "%016llx", h))\""
            let gz = ["html","js","css","svg","webmanifest"].contains(ext) && raw.count > 512 ? Gzip.compressBest(raw) : nil
            fileCache[name] = CachedAsset(raw: raw, gzip: gz, etag: etag, contentType: ct, cacheControl: cc)
        }
    }

    func start(core: RelayCore) async {
        self.core = core
        loadAssets()
        let srv = HTTPServer(address: .inet6(port: 7777), timeout: 60, pool: NoDelaySocketPool(base: HTTPServer.defaultPool()))
        let names = publicFiles
        await srv.appendRoute("*") { [weak self] req in
            guard let self else { return Self.notFound() }
            return try await self.handle(req, publicFiles: names)
        }
        self.server = srv
        NSLog("[Sonoris] listening on :7777 (%d cached assets)", fileCache.count)
        Task {
            do { try await srv.run() } catch { NSLog("[Sonoris] server stopped: \(error)") }
        }
    }

    private func acceptsGzip(_ req: HTTPRequest) -> Bool {
        (req.headers[HTTPHeader("Accept-Encoding")] ?? "").lowercased().contains("gzip")
    }

    private func serveAsset(_ name: String, req: HTTPRequest) -> HTTPResponse? {
        guard let a = fileCache[name] else { return nil }
        if req.headers[HTTPHeader("If-None-Match")] == a.etag {
            return HTTPResponse(statusCode: .notModified, headers: [.eTag: a.etag, .cacheControl: a.cacheControl])
        }
        let useGz = acceptsGzip(req) && a.gzip != nil
        var h: [HTTPHeader: String] = [.contentType: a.contentType, .cacheControl: a.cacheControl, .eTag: a.etag]
        if useGz { h[.contentEncoding] = "gzip" }
        return HTTPResponse(statusCode: .ok, headers: h, body: useGz ? a.gzip! : a.raw)
    }

    private func jsonRes(_ s: String, req: HTTPRequest? = nil, etag: String? = nil, cache: String = "no-store") -> HTTPResponse {
        if let etag, let inm = req?.headers[HTTPHeader("If-None-Match")], inm == etag {
            return HTTPResponse(statusCode: .notModified, headers: [.eTag: etag, .cacheControl: cache])
        }
        let raw = Data(s.utf8)
        let useGz = (req.map(acceptsGzip) ?? false) && raw.count > 512
        let gz = useGz ? Gzip.compress(raw) : nil
        var h: [HTTPHeader: String] = [.contentType: "application/json", .cacheControl: cache]
        if let etag { h[.eTag] = etag }
        if gz != nil { h[.contentEncoding] = "gzip" }
        return HTTPResponse(statusCode: .ok, headers: h, body: gz ?? raw)
    }

    private func dispatchCommand(_ kind: String, _ o: [String: Any], core: RelayCore, deviceID: String? = nil) async {
        switch kind {
        case "control":
            if let a = o["action"] as? String {
                await core.control(a, value: (o["value"] as? NSNumber)?.doubleValue, key: o["key"] as? String)
            }
        case "play":
            guard let k = o["key"] as? String else { return }
            if let m = o["mode"] as? String {
                if m == "remove" { await core.queueRemove(k, cid: o["cid"] as? String) }
                else { await core.queueInsert(k, next: m == "next", catalog: parseCat(o["catalog"] as? [String: Any])) }
            } else {
                let shuf = (o["shuffle"] as? NSNumber)?.boolValue ?? false
                await core.play(key: k, label: o["label"] as? String ?? "", ids: o["ids"] as? [String] ?? [], context: o["ctx"] as? String, shuffle: shuf, catalog: parseCat(o["catalog"] as? [String: Any]))
            }
        case "queue":
            if (o["action"] as? String) == "clear" { await core.clearQueue() }
            else if (o["action"] as? String) == "restore" {
                await core.restoreQueue(ids: o["ids"] as? [String] ?? [], label: o["label"] as? String ?? "")
            }
            else if (o["action"] as? String) == "jump", let k = o["key"] as? String {
                await core.queueJump(index: (o["index"] as? NSNumber)?.intValue, key: k, cid: o["cid"] as? String)
            }
            else if let f = (o["from"] as? NSNumber)?.intValue, let t = (o["to"] as? NSNumber)?.intValue {
                await core.queueReorder(from: f, to: t, cid: o["cid"] as? String, afterCid: o["afterCid"] as? String)
            }
        case "eq":
            let band: (Int, Double)? = (o["band"] as? NSNumber).flatMap { b in (o["value"] as? NSNumber).map { (b.intValue, $0.doubleValue) } }
            await core.applyEQ(enabled: (o["enabled"] as? NSNumber)?.boolValue, preamp: (o["preamp"] as? NSNumber)?.doubleValue, band: band,
                               profileID: (o["preset"] as? String) ?? (o["profileId"] as? String), autoEQ: (o["autoEQ"] as? NSNumber)?.boolValue,
                               fallbackID: o["fallback"] as? String, outputTarget: o["outputTarget"] as? String,
                               deviceID: (o["deviceId"] as? String) ?? deviceID, deviceTarget: o["deviceTarget"] as? String,
                               action: o["action"] as? String, eqMode: o["eqMode"] as? String,
                               parametric: o["parametric"] as? [[String: Any]])
        case "dj":
            await core.updateDJ(o)
        case "automix":
            _ = await core.setAutoMix(mode: o["mode"] as? String, seconds: (o["seconds"] as? NSNumber)?.intValue)
        case "theme":
            await MainActor.run { core.setTheme(theme: o["theme"] as? String, accent: o["accent"] as? String) }
        default: break
        }
    }

    func dispatchWSCommand(_ kind: String, _ o: [String: Any], core: RelayCore, deviceID: String? = nil) async {
        await dispatchCommand(kind, o, core: core, deviceID: deviceID)
    }

    private func handle(_ req: HTTPRequest, publicFiles: Set<String>) async throws -> HTTPResponse {
        guard let core else { return Self.notFound() }
        let path = req.path
        let reqKey = req.query["key"] ?? req.headers[HTTPHeader("X-Sonoris-Key")] ?? req.headers[HTTPHeader("X-Relay-Key")]
        let deviceID = req.headers[HTTPHeader("X-Device-Id")] ?? req.query["did"]
        let deviceName = req.headers[HTTPHeader("X-Device-Name")]
        let isPWA = (req.headers[HTTPHeader("X-Device-PWA")] ?? req.query["pwa"]) == "1"
        let ua = req.headers[HTTPHeader("User-Agent")]
        let ip = req.remoteIPAddress

        if path == "/" || path == "/index.html" { if let r = serveAsset("index.html", req: req) { return r } }
        let file = path.split(separator: "/").last.map(String.init) ?? ""
        if publicFiles.contains(file) { return serveAsset(file, req: req) ?? Self.notFound() }

        if path == "/api/pair" && req.method == .POST {
            let now = CFAbsoluteTimeGetCurrent()
            let clientKey = ip ?? "unknown"
            let blocked: Bool = pairLimiter.withLock { tbl in
                if tbl.count > 256 { tbl = tbl.filter { $0.value.until > now } }
                if let entry = tbl[clientKey], entry.until > now { return true }
                return false
            }
            if blocked {
                return HTTPResponse(statusCode: .tooManyRequests, headers: [.contentType: "application/json"], body: Data("{\"error\":\"rate_limited\"}".utf8))
            }
            let body = try await req.bodyData
            if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let code = obj["code"] as? String, await core.verifyPairingCode(code) {
                pairLimiter.withLock { $0.removeValue(forKey: clientKey) }
                let key = await core.accessKey
                let dID = (obj["deviceId"] as? String) ?? deviceID ?? UUID().uuidString
                await core.unrevokeDevice(dID)
                await core.touchDevice(id: dID, name: (obj["deviceName"] as? String) ?? deviceName, userAgent: ua, ip: ip, pwa: (obj["pwa"] as? Bool) ?? isPWA, online: nil)
                let d = (try? JSONSerialization.data(withJSONObject: ["ok": true, "key": key, "deviceId": dID])) ?? Data()
                return jsonRes(String(data: d, encoding: .utf8) ?? "{\"ok\":true}", req: req)
            }
            pairLimiter.withLock { tbl in
                let prev = tbl[clientKey]?.fails ?? 0
                let next = prev + 1
                let delay: Double = next >= 12 ? 60.0 : (next >= 8 ? 15.0 : (next >= 5 ? 2.0 : 0.0))
                tbl[clientKey] = (next, now + delay)
            }
            return HTTPResponse(statusCode: .unauthorized, headers: [.contentType: "application/json"], body: Data("{\"error\":\"invalid_code\"}".utf8))
        }

        // Fast nonisolated auth gate (zero @MainActor hop for /art & API requests)
        guard AuthCache.shared.isAuthorized(key: reqKey, deviceID: deviceID) else {
            return HTTPResponse(statusCode: .unauthorized, headers: [.contentType: "application/json"], body: Data("{\"error\":\"unauthorized\"}".utf8))
        }
        if let deviceID, !deviceID.isEmpty, path != "/art" && !path.hasPrefix("/ws-audio") {
            Task { @MainActor in core.touchDevice(id: deviceID, name: deviceName, userAgent: ua, ip: ip, pwa: isPWA, online: nil) }
        }

        switch path {
        case "/api/ping":
            let s: String = await MainActor.run {
                let eps = core.endpoints.map { ["kind":$0.kind,"label":$0.label,"detail":$0.detail,"url":$0.url] }
                return (try? JSONSerialization.data(withJSONObject: ["ok":true,"app":"Sonoris","demo":core.isDemoMode,"endpoints":eps])).flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":true}"
            }
            return jsonRes(s, req: req)
        case "/api/state":
            return jsonRes(await core.stateJSON(includeQueue: true), req: req)
        case "/api/library":
            if req.query["r"] != nil { await core.refreshLibrary(force: true) }
            let p = await core.libraryPayload()
            if req.headers[HTTPHeader("If-None-Match")] == p.etag {
                return HTTPResponse(statusCode: .notModified, headers: [.eTag: p.etag, .cacheControl: "no-cache"])
            }
            let useGz = acceptsGzip(req) && p.gzip != nil
            var h: [HTTPHeader: String] = [.contentType: "application/json", .eTag: p.etag, .cacheControl: "no-cache"]
            if useGz { h[.contentEncoding] = "gzip" }
            return HTTPResponse(statusCode: .ok, headers: h, body: useGz ? p.gzip! : p.raw)
        case "/api/refresh":
            await core.refreshLibrary(force: true); return jsonRes("{\"ok\":true}")
        case "/api/control":
            if let o = try? JSONSerialization.jsonObject(with: await req.bodyData) as? [String: Any] { await dispatchCommand("control", o, core: core) }
            return jsonRes("{\"ok\":true}")
        case "/api/play":
            if let o = try? JSONSerialization.jsonObject(with: await req.bodyData) as? [String: Any] { await dispatchCommand("play", o, core: core) }
            return jsonRes("{\"ok\":true}")
        case "/api/queue/reorder":
            if let o = try? JSONSerialization.jsonObject(with: await req.bodyData) as? [String: Any] { await dispatchCommand("queue", o, core: core) }
            return jsonRes("{\"ok\":true}")
        case "/api/queue/clear":
            await dispatchCommand("queue", ["action": "clear"], core: core); return jsonRes("{\"ok\":true}")
        case "/api/automix":
            if req.method == .POST, let o = try? JSONSerialization.jsonObject(with: await req.bodyData) as? [String: Any] {
                await dispatchCommand("automix", o, core: core)
            }
            return jsonRes(await core.autoMixJSON(), req: req)
        case "/api/eq":
            if req.method == .POST, let o = try? JSONSerialization.jsonObject(with: await req.bodyData) as? [String: Any] {
                await dispatchCommand("eq", o, core: core, deviceID: deviceID)
            }
            return jsonRes(await core.eqJSON(includeProfiles: true), req: req)
        case "/api/search":
            return jsonRes(await core.catalogSearch(req.query["q"] ?? ""), req: req)
        case "/api/catalog":
            if let o = try? JSONSerialization.jsonObject(with: await req.bodyData) as? [String: Any],
               let mode = o["mode"] as? String, let meta = parseCat(o["track"] as? [String: Any]) {
                let r = await core.executeCatalogAction(meta: meta, mode: mode)
                var obj: [String: Any] = ["ok": r.ok]
                if let err = r.error { obj["error"] = err }
                let body = (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":\(r.ok)}"
                return jsonRes(body)
            }
            return jsonRes("{\"ok\":false}")
        case "/api/devices":
            return jsonRes(await core.devicesJSON(), req: req)
        case "/api/devices/rename":
            if let o = try? JSONSerialization.jsonObject(with: await req.bodyData) as? [String: Any], let id = o["id"] as? String, let n = o["name"] as? String { await core.renameDevice(id: id, name: n) }
            return jsonRes(await core.devicesJSON(), req: req)
        case "/api/devices/remove", "/api/devices/revoke":
            if let o = try? JSONSerialization.jsonObject(with: await req.bodyData) as? [String: Any], let id = o["id"] as? String { await core.removeDevice(id: id) }
            return jsonRes(await core.devicesJSON(), req: req)
        case "/api/airplay":
            if req.method == .POST, let o = try? JSONSerialization.jsonObject(with: await req.bodyData) as? [String: Any], let n = o["name"] as? String {
                return jsonRes(await core.setAirPlay(name: n, selected: (o["selected"] as? NSNumber)?.boolValue, volume: (o["volume"] as? NSNumber)?.intValue, exclusive: (o["exclusive"] as? NSNumber)?.boolValue ?? false), req: req)
            }
            return jsonRes(await core.airPlayJSON(), req: req)
        case "/api/lyrics":
            return jsonRes(await core.currentLyricsPayload(), req: req)
        case "/api/stream":
            if req.method == .POST, let o = try? JSONSerialization.jsonObject(with: await req.bodyData) as? [String: Any], (o["requestPermission"] as? NSNumber)?.boolValue == true { _ = AudioStreamer.requestPermission() }
            var st = AudioStreamer.shared.stats(); st["permissionOK"] = AudioStreamer.hasPermission() || AuthCache.shared.isDemo
            return jsonRes((try? JSONSerialization.data(withJSONObject: st)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}", req: req)
        case "/api/stream-log":
            if let o = try? JSONSerialization.jsonObject(with: await req.bodyData) as? [String: Any],
               let evs = o["events"] as? [[String: Any]] {
                AudioStreamer.shared.recordClientLogs(evs)
            }
            return jsonRes("{\"ok\":true}")
        case "/api/stream-debug":
            let d = AudioStreamer.shared.debugReport()
            return jsonRes((try? JSONSerialization.data(withJSONObject: d)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}", req: req)
        case "/api/perf":
            let axOK = MusicController.shared.isAccessibilityTrusted(prompt: false)
            let perm: [String: Any] = [
                "accessibilityOK": axOK,
                "automationOK": await core.automationOK,
                "musicRunning": await core.musicRunning,
                "dacpPaired": DACPClient.shared.isPaired,
                "dacpConnected": DACPClient.shared.isConnected,
                "dspLive": CoreAudioTap.shared.isLive
            ]
            let d: [String: Any] = ["appleScript": PerfMetrics.shared.snapshotDict(), "audioStream": AudioStreamer.shared.stats(), "permissions": perm]
            return jsonRes((try? JSONSerialization.data(withJSONObject: d)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}", req: req)
        case "/api/dj":
            if req.method == .POST, let o = try? JSONSerialization.jsonObject(with: await req.bodyData) as? [String: Any] {
                await core.updateDJ(o)
            }
            return jsonRes(await core.djJSON(), req: req)
        case "/api/dj/freeze":
            let o = (try? JSONSerialization.jsonObject(with: await req.bodyData) as? [String: Any]) ?? [:]
            let beats = (o["beats"] as? NSNumber)?.intValue ?? 4
            return jsonRes(await core.freezeDJLoop(beats: beats), req: req)
        case "/api/dj/upload":
            let data = try await req.bodyData
            guard !data.isEmpty, data.count <= 40_000_000 else {
                return HTTPResponse(statusCode: .badRequest, headers: [.contentType: "application/json"], body: Data("{\"ok\":false,\"error\":\"invalid_size\"}".utf8))
            }
            let name = req.query["name"] ?? "Track.m4a"
            let pad = req.query["pad"].flatMap(Int.init)
            return jsonRes(await core.loadDJAudio(data: data, filename: name, pad: pad), req: req)
        case "/api/dj/pad-clear":
            let o = (try? JSONSerialization.jsonObject(with: await req.bodyData) as? [String: Any]) ?? [:]
            let pad = (o["pad"] as? NSNumber)?.intValue ?? -1
            return jsonRes(await core.clearDJPad(pad), req: req)
        case "/api/dacp/status":
            let pin = await core.dacpPairingPIN
            var d: [String: Any] = ["paired": DACPClient.shared.isPaired, "connected": DACPClient.shared.isConnected]
            if let pin { d["pin"] = pin }
            return jsonRes((try? JSONSerialization.data(withJSONObject: d)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}", req: req)
        case "/api/dacp/pair":
            await core.startDACPPairing()
            let pin = await core.dacpPairingPIN ?? ""
            return jsonRes("{\"ok\":\(!pin.isEmpty ? "true" : "false"),\"pin\":\"\(pin)\"}")
        case "/api/dacp/unpair":
            await core.unpairDACP()
            return jsonRes("{\"ok\":true}")
        case "/stream":
            let sub = AudioStreamer.shared.subscribe(demoMode: AuthCache.shared.isDemo, deviceID: deviceID)
            return HTTPResponse(statusCode: .ok, headers: [.contentType: "audio/wav", .cacheControl: "no-store"], body: HTTPBodySequence(from: AudioChunkByteSequence(stream: sub.stream), suggestedBufferSize: 16_384))
        case "/ws-audio-alac":
            return try await WebSocketHTTPHandler(handler: MessageFrameWSHandler(handler: AudioStreamLosslessWSHandler(codec: .alac, demoMode: AuthCache.shared.isDemo, deviceID: deviceID))).handleRequest(req)
        case "/ws-audio-flac", "/ws-audio-lossless":
            return try await WebSocketHTTPHandler(handler: MessageFrameWSHandler(handler: AudioStreamLosslessWSHandler(codec: .flac, demoMode: AuthCache.shared.isDemo, deviceID: deviceID))).handleRequest(req)
        case "/ws-audio-pcm":
            return try await WebSocketHTTPHandler(handler: MessageFrameWSHandler(handler: AudioStreamPCMWSHandler(demoMode: AuthCache.shared.isDemo, deviceID: deviceID))).handleRequest(req)
        case "/art":
            let pl = req.query["pl"] ?? "library", id = req.query["id"] ?? "", w = Int(req.query["w"] ?? "300") ?? 300
            if let data = await core.sizedArtwork(trackID: id, playlist: pl, width: w) {
                return HTTPResponse(statusCode: .ok, headers: [.contentType: "image/jpeg", .cacheControl: "public, max-age=31536000, immutable"], body: data)
            }
            return Self.notFound()
        case "/ws":
            return try await WebSocketHTTPHandler(handler: MessageFrameWSHandler(handler: RelayWSHandler(server: self, core: core, deviceID: deviceID, ua: ua, ip: ip, pwa: isPWA))).handleRequest(req)
        default: return Self.notFound()
        }
    }

    private func parseCat(_ d: [String: Any]?) -> CatalogMeta? {
        guard let d, let id = d["id"] as? String, !id.isEmpty, let url = d["url"] as? String, !url.isEmpty else { return nil }
        return CatalogMeta(id: id, n: d["n"] as? String ?? "", a: d["a"] as? String ?? "", al: d["al"] as? String ?? "",
                           d: (d["d"] as? NSNumber)?.doubleValue ?? 0, art: d["art"] as? String ?? "", url: url,
                           genre: d["g"] as? String, preview: d["preview"] as? String)
    }

    private static func notFound() -> HTTPResponse { HTTPResponse(statusCode: .notFound, body: Data("not found".utf8)) }
}

struct RelayWSHandler: WSMessageHandler {
    let server: RelayServer; let core: RelayCore; let deviceID: String?; let ua: String?; let ip: String?; let pwa: Bool

    func makeMessages(for client: AsyncStream<WSMessage>) async throws -> AsyncStream<WSMessage> {
        let (stream, cont) = AsyncStream<WSMessage>.makeStream(bufferingPolicy: .bufferingNewest(256))
        let id = UUID()
        Task { [server, core, deviceID, ua, ip, pwa] in
            await core.hub.add(id, deviceID: deviceID, cont)
            await core.syncClientCount()
            if let d = deviceID, !d.isEmpty { await core.touchDevice(id: d, name: nil, userAgent: ua, ip: ip, pwa: pwa, online: true) }
            await core.wakePoll()
            // Single-frame initial hydration eliminates 4 startup HTTP round trips over WAN
            cont.yield(.text(await core.initJSON()))
            for await msg in client {
                if let d = deviceID, AuthCache.shared.isRevoked(d) { break }
                guard case .text(let s) = msg, let data = s.data(using: .utf8),
                      let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let t = o["t"] as? String else { continue }
                switch t {
                case "ping":
                    let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
                    let c = (o["c"] as? NSNumber)?.int64Value ?? 0
                    cont.yield(.text("{\"t\":\"pong\",\"ts\":\(nowMs),\"c\":\(c)}"))
                case "cmd":
                    await server.dispatchWSCommand(o["kind"] as? String ?? "", o, core: core, deviceID: deviceID)
                default: break
                }
            }
            let removed = await core.hub.remove(id)
            await core.syncClientCount()
            let online = await core.hub.activeDeviceIDs
            if let d = removed { await core.touchDevice(id: d, name: nil, userAgent: nil, ip: nil, pwa: nil, online: online.contains(d)) }
            cont.finish()
        }
        return stream
    }
}

struct AudioStreamLosslessWSHandler: WSMessageHandler {
    let codec: LosslessCodec
    let demoMode: Bool
    let deviceID: String?
    func makeMessages(for client: AsyncStream<WSMessage>) async throws -> AsyncStream<WSMessage> {
        let (out, cont) = AsyncStream<WSMessage>.makeStream(bufferingPolicy: .bufferingNewest(64))
        let sub = AudioStreamer.shared.subscribeLossless(codec: codec, demoMode: demoMode, deviceID: deviceID)
        Task {
            let pump = Task { for await frag in sub.stream { cont.yield(.data(frag)) }; cont.finish() }
            for await _ in client {}
            pump.cancel(); AudioStreamer.shared.unsubscribe(sub.id); cont.finish()
        }
        return out
    }
}

struct AudioStreamPCMWSHandler: WSMessageHandler {
    let demoMode: Bool
    let deviceID: String?
    func makeMessages(for client: AsyncStream<WSMessage>) async throws -> AsyncStream<WSMessage> {
        let (out, cont) = AsyncStream<WSMessage>.makeStream(bufferingPolicy: .bufferingNewest(96))
        let sub = AudioStreamer.shared.subscribePCM(demoMode: demoMode, deviceID: deviceID)
        Task {
            let pump = Task { for await pkt in sub.stream { cont.yield(.data(pkt)) }; cont.finish() }
            for await _ in client {}
            pump.cancel(); AudioStreamer.shared.unsubscribe(sub.id); cont.finish()
        }
        return out
    }
}
