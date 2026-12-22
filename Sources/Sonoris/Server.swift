import Foundation
import FlyingFox
import FlyingSocks

final class RelayServer: @unchecked Sendable {
    private var server: HTTPServer?
    private weak var core: RelayCore?
    private let port: UInt16 = 7777

    private func webRoot() -> URL? {
        if let r = Bundle.main.resourceURL?.appendingPathComponent("Web"),
           FileManager.default.fileExists(atPath: r.path) { return r }
        let src = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Web")
        if FileManager.default.fileExists(atPath: src.path) { return src }
        return nil
    }

    func start(core: RelayCore) async {
        self.core = core
        let server = HTTPServer(port: port)
        self.server = server

        let publicFiles: Set<String> = [
            "index.html", "app.js", "app.css", "sw.js", "manifest.webmanifest",
            "icon-192.png", "icon-512.png", "icon-maskable-512.png",
            "apple-touch-icon.png", "favicon.png", "favicon.ico"
        ]

        for route in ["GET /", "GET /*", "POST /", "POST /*"] {
            await server.appendRoute(HTTPRoute(route)) { [weak self] req in
                try await self?.handle(req, publicFiles: publicFiles) ?? Self.notFound()
            }
        }

        NSLog("[Sonoris] listening on :7777")
        do {
            try await server.run()
        } catch {
            NSLog("[Sonoris] server stopped: \(error)")
        }
    }

    // MARK: - Router

    private func handle(_ req: HTTPRequest, publicFiles: Set<String>) async throws -> HTTPResponse {
        guard let core else { return Self.notFound() }
        let path = req.path
        let reqKey = req.query["key"] ?? req.headers[HTTPHeader("X-Relay-Key")] ?? req.headers[HTTPHeader("X-Sonoris-Key")]
        let deviceID = req.headers[HTTPHeader("X-Device-Id")] ?? req.query["did"]
        let deviceName = req.headers[HTTPHeader("X-Device-Name")]
        let isPWA = (req.headers[HTTPHeader("X-Device-PWA")] ?? req.query["pwa"]) == "1"
        let ua = req.headers[HTTPHeader("User-Agent")]
        let ip = req.remoteIPAddress

        // Public shell & PWA assets (no user data exposed; enables #auth screen & Home Screen launch)
        if path == "/" || path == "/index.html" {
            if let r = serveFile(name: "index.html") { return r }
        }
        let fileName = path.split(separator: "/").last.map(String.init) ?? ""
        if publicFiles.contains(fileName) {
            if let r = serveFile(name: fileName) { return r }
            return Self.notFound()
        }

        // Public pairing endpoint: exchange 6-digit PIN for accessKey
        if path == "/api/pair" && req.method == .POST {
            let body = try await req.bodyData
            if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let code = obj["code"] as? String {
                let expected = await core.pairingCode
                let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
                if !expected.isEmpty && trimmed == expected {
                    let key = await core.accessKey
                    let dID = (obj["deviceId"] as? String) ?? deviceID ?? UUID().uuidString
                    let dName = (obj["deviceName"] as? String) ?? deviceName
                    let dPWA = (obj["pwa"] as? Bool) ?? isPWA
                    await core.unrevokeDevice(dID)
                    await core.touchDevice(id: dID, name: dName, userAgent: ua, ip: ip, pwa: dPWA, online: nil)
                    await core.rotatePairingCode()
                    let payload = ["ok": true, "key": key, "deviceId": dID] as [String: Any]
                    if let d = try? JSONSerialization.data(withJSONObject: payload),
                       let s = String(data: d, encoding: .utf8) {
                        return jsonResponse(s)
                    }
                }
            }
            return HTTPResponse(statusCode: .unauthorized,
                                headers: HTTPHeaders([.contentType: "application/json"]),
                                body: Data("{\"error\":\"invalid_code\"}".utf8))
        }

        // Auth check for all API, WebSocket, and artwork endpoints
        let accessKey = await core.accessKey
        let revoked = await core.isDeviceRevoked(deviceID)
        guard reqKey == accessKey, !revoked else {
            return HTTPResponse(statusCode: .unauthorized,
                                headers: HTTPHeaders([.contentType: "application/json"]),
                                body: Data("{\"error\":\"unauthorized\"}".utf8))
        }

        if let deviceID, !deviceID.isEmpty, path != "/art" {
            await core.touchDevice(id: deviceID, name: deviceName, userAgent: ua, ip: ip, pwa: isPWA, online: nil)
        }

        switch path {
        case "/api/ping":
            let epJSON: String = await MainActor.run {
                let eps = core.endpoints.map { ["kind": $0.kind, "label": $0.label, "detail": $0.detail, "url": $0.url] }
                let d = (try? JSONSerialization.data(withJSONObject: ["ok": true, "endpoints": eps, "app": "Sonoris"])) ?? Data("{\"ok\":true}".utf8)
                return String(data: d, encoding: .utf8) ?? "{\"ok\":true}"
            }
            return jsonResponse(epJSON)

        case "/api/state":
            return jsonResponse(await core.stateJSON())

        case "/api/library":
            let force = req.query["r"] != nil
            if force { await core.refreshLibrary(force: true) }
            else { await core.refreshLibraryIfStale() }
            return jsonResponse(await core.libraryJSON())

        case "/api/refresh":
            await core.refreshLibrary(force: true)
            return jsonResponse("{\"ok\":true}")

        case "/api/control":
            let body = try await req.bodyData
            if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let action = obj["action"] as? String {
                await core.control(action, value: (obj["value"] as? NSNumber)?.doubleValue,
                                   key: obj["key"] as? String)
            }
            return jsonResponse("{\"ok\":true}")

        case "/api/play":
            let body = try await req.bodyData
            if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let keyV = obj["key"] as? String {
                let catMeta = parseCatalogMeta(obj["catalog"] as? [String: Any])
                if let mode = obj["mode"] as? String {
                    switch mode {
                    case "next": await core.queueInsert(keyV, next: true, catalog: catMeta)
                    case "later": await core.queueInsert(keyV, next: false, catalog: catMeta)
                    case "remove": await core.queueRemove(keyV)
                    default: break
                    }
                } else {
                    let ids = (obj["ids"] as? [String]) ?? [keyV]
                    let label = (obj["label"] as? String) ?? ""
                    await core.play(key: keyV, label: label, ids: ids, catalog: catMeta)
                }
            }
            return jsonResponse("{\"ok\":true}")

        case "/api/queue/reorder":
            let body = try await req.bodyData
            if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let from = (obj["from"] as? NSNumber)?.intValue,
               let to = (obj["to"] as? NSNumber)?.intValue {
                await core.queueReorder(from: from, to: to)
            }
            return jsonResponse("{\"ok\":true}")

        case "/api/eq":
            if req.method == .POST {
                let body = try await req.bodyData
                if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                    let band: (Int, Double)? = {
                        guard let i = (obj["band"] as? NSNumber)?.intValue,
                              let v = (obj["value"] as? NSNumber)?.doubleValue else { return nil }
                        return (i, v)
                    }()
                    await core.applyEQ(
                        enabled: (obj["enabled"] as? NSNumber)?.boolValue,
                        preamp: (obj["preamp"] as? NSNumber)?.doubleValue,
                        band: band,
                        profileID: obj["preset"] as? String ?? obj["profileId"] as? String,
                        autoEQ: (obj["autoEQ"] as? NSNumber)?.boolValue,
                        fallbackID: obj["fallback"] as? String,
                        action: obj["action"] as? String
                    )
                }
            }
            return jsonResponse(await core.eqJSON())

        case "/api/search":
            let q = req.query["q"] ?? ""
            return jsonResponse(await core.catalogSearch(q))

        case "/api/catalog":
            let body = try await req.bodyData
            if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let mode = obj["mode"] as? String,
               let catDict = obj["track"] as? [String: Any],
               let meta = parseCatalogMeta(catDict) {
                let res = await core.executeCatalogAction(meta: meta, mode: mode)
                if let err = res.error {
                    let safeErr = err.replacingOccurrences(of: "\"", with: "")
                    return jsonResponse("{\"ok\":\(res.ok),\"error\":\"\(safeErr)\"}")
                }
                return jsonResponse("{\"ok\":\(res.ok)}")
            }
            return jsonResponse("{\"ok\":false}")

        case "/api/devices":
            return jsonResponse(await core.devicesJSON())

        case "/api/devices/rename":
            let body = try await req.bodyData
            if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let id = obj["id"] as? String,
               let name = obj["name"] as? String {
                await core.renameDevice(id: id, name: name)
            }
            return jsonResponse(await core.devicesJSON())

        case "/api/devices/revoke":
            let body = try await req.bodyData
            if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let id = obj["id"] as? String {
                await core.revokeDevice(id: id)
            }
            return jsonResponse(await core.devicesJSON())

        case "/api/devices/remove":
            let body = try await req.bodyData
            if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let id = obj["id"] as? String {
                await core.removeDevice(id: id)
            }
            return jsonResponse(await core.devicesJSON())

        case "/api/airplay":
            if req.method == .POST {
                let body = try await req.bodyData
                if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let name = obj["name"] as? String {
                    let selected = (obj["selected"] as? NSNumber)?.boolValue
                    let volume = (obj["volume"] as? NSNumber)?.intValue
                    let exclusive = (obj["exclusive"] as? NSNumber)?.boolValue ?? false
                    return jsonResponse(await core.setAirPlay(name: name, selected: selected, volume: volume, exclusive: exclusive))
                }
            }
            return jsonResponse(await core.airPlayJSON())

        case "/api/stream":
            if req.method == .POST {
                let body = try await req.bodyData
                if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   (obj["requestPermission"] as? NSNumber)?.boolValue == true {
                    _ = AudioStreamer.requestPermission()
                }
            }
            let demo = await core.isDemoMode
            let perm = AudioStreamer.hasPermission() || demo
            var st = AudioStreamer.shared.stats()
            st["permissionOK"] = perm
            let data = (try? JSONSerialization.data(withJSONObject: st)) ?? Data("{\"active\":false}".utf8)
            return jsonResponse(String(data: data, encoding: .utf8) ?? "{\"active\":false}")

        case "/api/queue/clear":
            await core.clearQueue()
            return jsonResponse("{\"ok\":true}")

        case "/api/automix":
            if req.method == .POST {
                let body = try await req.bodyData
                if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                    let mode = obj["mode"] as? String
                    let seconds = (obj["seconds"] as? NSNumber)?.intValue
                    return jsonResponse(await core.setAutoMix(mode: mode, seconds: seconds))
                }
            }
            return jsonResponse(await core.autoMixJSON())

        case "/api/perf":
            let payload: [String: Any] = [
                "appleScript": PerfMetrics.shared.snapshotDict(),
                "audioStream": AudioStreamer.shared.stats()
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            return jsonResponse(String(data: data, encoding: .utf8) ?? "{}")

        case "/ws-audio":
            let demo = await core.isDemoMode
            let wsHandler = WebSocketHTTPHandler(
                handler: MessageFrameWSHandler(
                    handler: AudioStreamWSHandler(demoMode: demo)
                )
            )
            return try await wsHandler.handleRequest(req)

        case "/stream":
            let demo = await core.isDemoMode
            let sub = AudioStreamer.shared.subscribe(demoMode: demo)
            return HTTPResponse(
                statusCode: .ok,
                headers: HTTPHeaders([
                    .contentType: "audio/wav",
                    .cacheControl: "no-store"
                ]),
                body: HTTPBodySequence(from: AudioChunkByteSequence(stream: sub.stream), suggestedBufferSize: 16_384)
            )

        case "/art":
            let pl = req.query["pl"] ?? "library"
            let id = req.query["id"] ?? ""
            let w = Int(req.query["w"] ?? "300") ?? 300
            if let data = await core.sizedArtwork(trackID: id, playlist: pl, width: w) {
                return HTTPResponse(statusCode: .ok,
                                    headers: [.contentType: "image/jpeg", .cacheControl: "max-age=86400"],
                                    body: data)
            }
            return Self.notFound()

        case "/ws":
            let wsHandler = WebSocketHTTPHandler(
                handler: MessageFrameWSHandler(
                    handler: RelayWSHandler(core: core, deviceID: deviceID, userAgent: ua, ip: ip, pwa: isPWA)
                )
            )
            return try await wsHandler.handleRequest(req)

        default:
            break
        }
        return Self.notFound()
    }

    private func parseCatalogMeta(_ dict: [String: Any]?) -> CatalogMeta? {
        guard let dict,
              let id = dict["id"] as? String, !id.isEmpty,
              let url = dict["url"] as? String, !url.isEmpty else { return nil }
        return CatalogMeta(
            id: id,
            n: (dict["n"] as? String) ?? "",
            a: (dict["a"] as? String) ?? "",
            al: (dict["al"] as? String) ?? "",
            d: (dict["d"] as? NSNumber)?.doubleValue ?? 0,
            art: (dict["art"] as? String) ?? "",
            url: url,
            genre: dict["g"] as? String,
            preview: dict["preview"] as? String
        )
    }

    private func serveFile(name: String) -> HTTPResponse? {
        guard let root = webRoot() else { return nil }
        let url = root.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let type: String
        switch URL(fileURLWithPath: name).pathExtension.lowercased() {
        case "html": type = "text/html; charset=utf-8"
        case "js": type = "text/javascript; charset=utf-8"
        case "css": type = "text/css; charset=utf-8"
        case "png": type = "image/png"
        case "svg": type = "image/svg+xml"
        case "webmanifest", "json": type = "application/manifest+json"
        case "ico": type = "image/x-icon"
        default: type = "application/octet-stream"
        }
        let cache = name == "index.html" ? "no-cache" : "max-age=300"
        return HTTPResponse(statusCode: .ok,
                            headers: [.contentType: type, .cacheControl: cache],
                            body: data)
    }

    private static func notFound() -> HTTPResponse {
        HTTPResponse(statusCode: .notFound, body: Data("not found".utf8))
    }

    private func jsonResponse(_ s: String) -> HTTPResponse {
        HTTPResponse(statusCode: .ok, headers: HTTPHeaders([.contentType: "application/json"]), body: Data(s.utf8))
    }
}

// MARK: - WebSocket

struct RelayWSHandler: WSMessageHandler {
    let core: RelayCore
    let deviceID: String?
    let userAgent: String?
    let ip: String?
    let pwa: Bool

    func makeMessages(for client: AsyncStream<WSMessage>) async throws -> AsyncStream<WSMessage> {
        let (stream, cont) = AsyncStream<WSMessage>.makeStream(bufferingPolicy: .bufferingNewest(512))
        let id = UUID()
        Task { [core, deviceID, userAgent, ip, pwa] in
            var activeDevID = deviceID
            await core.hub.add(id, deviceID: activeDevID, cont)
            if let activeDevID, !activeDevID.isEmpty {
                await core.touchDevice(id: activeDevID, name: nil, userAgent: userAgent, ip: ip, pwa: pwa, online: true)
            }
            cont.yield(.text(core.helloJSON()))
            cont.yield(.text(await core.stateJSON()))
            for await msg in client {
                if case .text(let s) = msg,
                   let data = s.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   (obj["t"] as? String) == "hello" {
                    if let did = obj["deviceId"] as? String, !did.isEmpty {
                        activeDevID = did
                        await core.hub.add(id, deviceID: did, cont)
                        await core.touchDevice(
                            id: did,
                            name: obj["deviceName"] as? String,
                            userAgent: userAgent,
                            ip: ip,
                            pwa: obj["pwa"] as? Bool ?? pwa,
                            online: true
                        )
                    }
                    cont.yield(.text(await core.stateJSON()))
                }
            }
            let removedDevID = await core.hub.remove(id)
            let onlineIDs = await core.hub.activeDeviceIDs
            await core.syncOnlineDevices(onlineIDs)
            if let d = removedDevID {
                await core.touchDevice(id: d, name: nil, userAgent: nil, ip: nil, pwa: nil, online: onlineIDs.contains(d))
            }
            cont.finish()
        }
        return stream
    }
}

struct AudioStreamWSHandler: WSMessageHandler {
    let demoMode: Bool

    func makeMessages(for client: AsyncStream<WSMessage>) async throws -> AsyncStream<WSMessage> {
        let (outStream, outCont) = AsyncStream<WSMessage>.makeStream(bufferingPolicy: .bufferingNewest(32))
        let sub = AudioStreamer.shared.subscribePCM16(demoMode: demoMode)
        Task {
            let pumpTask = Task {
                for await pkt in sub.stream {
                    outCont.yield(.data(pkt))
                }
                outCont.finish()
            }
            for await _ in client { }
            pumpTask.cancel()
            AudioStreamer.shared.unsubscribe(sub.id)
            outCont.finish()
        }
        return outStream
    }
}
