import Foundation
import CryptoKit
import Darwin

// MARK: - DACP Queue Models

struct DACPQueueItem: Sendable {
    let index: Int             // 0-based index within upcoming tracks
    let itemID: UInt32         // dmap.itemid from ceQs[3]
    let playlistID: UInt32     // container id from ceQs[1]
    let persistentID: String?  // 16-char uppercase hex matching ITLibrary persistent ID
    let title: String
    let artist: String
    let album: String
    let durationSec: Double
}

struct DACPQueueSnapshot: Sendable {
    let sourceLabel: String
    let hasManualQueue: Bool
    let upcoming: [DACPQueueItem]
    let shuffle: Bool
    let repeatMode: Int
}

// MARK: - DMAP Binary Codec

private enum DMAPNode {
    case container(String, [DMAPNode])
    case atom(String, Data)

    var tag: String {
        switch self {
        case .container(let t, _), .atom(let t, _): return t
        }
    }
}

private enum DMAPCodec {
    static let containers: Set<String> = [
        "msrv", "mlog", "caci", "mlcl", "mlit", "ceQR", "ceQS",
        "avdb", "adbs", "aply", "apso", "cmst", "cacr", "cmpa", "mdcl"
    ]

    static func chunk(_ tag: String, _ payload: Data) -> Data {
        var out = Data(capacity: 8 + payload.count)
        out.append(contentsOf: tag.utf8.prefix(4))
        var len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    static func parse(_ data: Data) -> [DMAPNode] {
        var nodes: [DMAPNode] = []
        var offset = data.startIndex
        let end = data.endIndex
        while offset + 8 <= end {
            guard let tag = String(bytes: data[offset..<(offset + 4)], encoding: .isoLatin1) else { break }
            let len = readUInt32(data, at: offset + 4)
            let valStart = offset + 8
            let valEnd = valStart + Int(len)
            guard valEnd <= end else { break }
            let slice = data[valStart..<valEnd]
            offset = valEnd
            if containers.contains(tag) {
                nodes.append(.container(tag, parse(Data(slice))))
            } else {
                nodes.append(.atom(tag, Data(slice)))
            }
        }
        return nodes
    }

    static func firstAtom(_ nodes: [DMAPNode], tag: String) -> Data? {
        for n in nodes {
            switch n {
            case .atom(let t, let d) where t == tag:
                return d
            case .container(_, let kids):
                if let hit = firstAtom(kids, tag: tag) { return hit }
            default:
                break
            }
        }
        return nil
    }

    static func firstContainer(_ nodes: [DMAPNode], tag: String) -> [DMAPNode]? {
        for n in nodes {
            switch n {
            case .container(let t, let kids):
                if t == tag { return kids }
                if let hit = firstContainer(kids, tag: tag) { return hit }
            default:
                break
            }
        }
        return nil
    }

    static func readUInt32(_ d: Data, at idx: Data.Index = 0) -> UInt32 {
        guard idx + 4 <= d.endIndex else { return 0 }
        return (UInt32(d[idx]) << 24)
             | (UInt32(d[idx + 1]) << 16)
             | (UInt32(d[idx + 2]) << 8)
             | UInt32(d[idx + 3])
    }

    static func readInt32(_ d: Data, at idx: Data.Index = 0) -> Int32 {
        Int32(bitPattern: readUInt32(d, at: idx))
    }

    static func readUInt64(_ d: Data, at idx: Data.Index = 0) -> UInt64 {
        guard idx + 8 <= d.endIndex else { return 0 }
        var v: UInt64 = 0
        for i in 0..<8 { v = (v << 8) | UInt64(d[idx + i]) }
        return v
    }

    static func readInt(_ d: Data) -> UInt64 {
        switch d.count {
        case 1: return UInt64(d[d.startIndex])
        case 2: return (UInt64(d[d.startIndex]) << 8) | UInt64(d[d.startIndex + 1])
        case 4: return UInt64(readUInt32(d, at: d.startIndex))
        case 8: return readUInt64(d, at: d.startIndex)
        default: return 0
        }
    }

    static func readString(_ d: Data) -> String {
        String(data: d, encoding: .utf8) ?? ""
    }
}

// MARK: - Raw Localhost HTTP/1.1 Transport (Preserves Unencoded Single Quotes Required by Music.app)

private struct DACPHTTPResponse {
    let status: Int
    let body: Data
}

private enum DACPTransport {
    /// Connects to 127.0.0.1:<port> and sends an exact raw HTTP/1.1 GET without percent-encoding `'`.
    /// macOS 26 Music.app's DACP query parser requires literal `'edit-param.move-pair:src,dst'` in query strings.
    static func get(port: Int, path: String, timeoutSec: Int = 3) -> DACPHTTPResponse? {
        guard port > 0 && port < 65536 else { return nil }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var nosig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: timeoutSec, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard connected else { return nil }

        let req = "GET \(path) HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(port)\r\n"
            + "Connection: close\r\n"
            + "Viewer-Only-Client: 1\r\n"
            + "Client-DAAP-Version: 3.13\r\n"
            + "Client-iTunes-Sharing-Version: 3.13\r\n"
            + "Client-DACP-Version: 1.3\r\n"
            + "User-Agent: Remote/10000\r\n\r\n"

        let reqBytes = Array(req.utf8)
        var sent = 0
        while sent < reqBytes.count {
            let n = reqBytes.withUnsafeBufferPointer { ptr in
                Darwin.send(fd, ptr.baseAddress!.advanced(by: sent), reqBytes.count - sent, 0)
            }
            if n <= 0 { return nil }
            sent += n
        }

        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 16_384)
        var headerEnd: Data.Index?
        var contentLength: Int?
        var isChunked = false

        while true {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            raw.append(contentsOf: buf[0..<n])
            if headerEnd == nil, let range = raw.range(of: Data([13, 10, 13, 10])) {
                headerEnd = range.upperBound
                let hdrStr = String(data: raw[..<range.lowerBound], encoding: .isoLatin1) ?? ""
                for line in hdrStr.split(separator: "\r\n").dropFirst() {
                    let parts = line.split(separator: ":", maxSplits: 1)
                    guard parts.count == 2 else { continue }
                    let k = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
                    let v = parts[1].trimmingCharacters(in: .whitespaces).lowercased()
                    if k == "content-length", let cl = Int(v) { contentLength = cl }
                    if k == "transfer-encoding", v.contains("chunked") { isChunked = true }
                }
            }
            if let he = headerEnd, let cl = contentLength, raw.count - he >= cl { break }
        }

        guard let he = headerEnd else { return nil }
        let statusLine = String(data: raw[..<he], encoding: .isoLatin1)?.split(separator: "\r\n").first ?? ""
        let statusParts = statusLine.split(separator: " ")
        guard statusParts.count >= 2, let code = Int(statusParts[1]) else { return nil }

        var body = Data(raw[he...])
        if let cl = contentLength, body.count > cl { body = body.prefix(cl) }
        else if isChunked { body = decodeChunked(body) }
        return DACPHTTPResponse(status: code, body: body)
    }

    private static func decodeChunked(_ data: Data) -> Data {
        var out = Data()
        var i = data.startIndex
        let crlf = Data([13, 10])
        while i < data.endIndex {
            guard let lineEnd = data[i...].range(of: crlf) else { break }
            let hexStr = String(data: data[i..<lineEnd.lowerBound], encoding: .ascii)?
                .split(separator: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let size = Int(hexStr, radix: 16), size > 0 else { break }
            let chunkStart = lineEnd.upperBound
            let chunkEnd = chunkStart + size
            guard chunkEnd <= data.endIndex else { break }
            out.append(data[chunkStart..<chunkEnd])
            i = chunkEnd + 2
        }
        return out
    }
}

// MARK: - Bonjour Discovery Helper (_touch-able._tcp.)

private final class LocalMusicDiscoverer: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private var browser: NetServiceBrowser?
    private var pending: [NetService] = []
    private var resolvedPort: Int = 0
    private var done = false

    func discover(timeout: TimeInterval = 2.4) -> Int {
        let b = NetServiceBrowser()
        b.delegate = self
        browser = b
        b.searchForServices(ofType: "_touch-able._tcp.", inDomain: "local.")
        let deadline = Date().addingTimeInterval(timeout)
        while !done && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.06))
        }
        b.stop()
        pending.forEach { $0.stop() }
        pending.removeAll()
        browser = nil
        return resolvedPort
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        service.delegate = self
        pending.append(service)
        service.resolve(withTimeout: 2.0)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        NSLog("[Sonoris DACP] Bonjour browse failed: \(errorDict)")
        done = true
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard !done, sender.port > 0 else { return }
        // Probe localhost /server-info so we strictly bind THIS Mac's Music.app, never a LAN neighbor.
        if let res = DACPTransport.get(port: sender.port, path: "/server-info", timeoutSec: 1),
           res.status == 200,
           DMAPCodec.firstAtom(DMAPCodec.parse(res.body), tag: "mstt") != nil {
            resolvedPort = sender.port
            done = true
        }
    }
}

// MARK: - Built-In 4-Digit PIN Pairing Server (_touch-remote._tcp.)

private final class DACPPairingSession: @unchecked Sendable {
    let pin: String
    private let pairChallenge: String
    private let pairingGuid: String
    private let svcName: String
    private let onPaired: @Sendable (String) -> Void
    private var listenFD: Int32 = -1
    private var service: NetService?
    private var stopFlag = false
    private let lock = NSLock()

    init(onPaired: @escaping @Sendable (String) -> Void) {
        self.pin = String(format: "%04d", Int.random(in: 1000...9999))
        self.pairChallenge = Self.randomHex(bytes: 8)
        self.pairingGuid = Self.randomHex(bytes: 8)
        self.svcName = Self.randomHex(bytes: 20)
        self.onPaired = onPaired
    }

    private static func randomHex(bytes count: Int) -> String {
        var arr = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &arr)
        return arr.map { String(format: "%02X", $0) }.joined()
    }

    func start() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var nosig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = INADDR_ANY.bigEndian

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bound, Darwin.listen(fd, 8) == 0 else { close(fd); return false }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &addrLen)
            }
        }
        let port = Int32(UInt16(bigEndian: boundAddr.sin_port))
        guard port > 0 else { close(fd); return false }

        lock.lock(); listenFD = fd; lock.unlock()

        // Publish _touch-remote._tcp. on main RunLoop so Music.app immediately shows "Sonoris" under Devices.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isStopped else { return }
            let svc = NetService(domain: "local.", type: "_touch-remote._tcp.", name: self.svcName, port: port)
            let txt: [String: Data] = [
                "DvNm": Data("Sonoris".utf8),
                "RemV": Data("10000".utf8),
                "DvTy": Data("iPhone".utf8),
                "RemN": Data("Remote".utf8),
                "txtvers": Data("1".utf8),
                "Pair": Data(self.pairChallenge.utf8)
            ]
            svc.setTXTRecord(NetService.data(fromTXTRecord: txt))
            svc.publish()
            self.lock.lock(); self.service = svc; self.lock.unlock()
        }

        // Accept HTTP /pair requests on a lightweight utility thread
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop(fd: fd)
        }
        return true
    }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }; return stopFlag
    }

    func stop() {
        lock.lock()
        stopFlag = true
        let fd = listenFD; listenFD = -1
        let svc = service; service = nil
        lock.unlock()
        if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR); Darwin.close(fd) }
        if let svc { DispatchQueue.main.async { svc.stop() } }
    }

    private func expectedHashes() -> (String, String) {
        let pinUTF16LE = pin.data(using: .utf16LittleEndian) ?? Data()
        func md5Hex(_ challenge: String) -> String {
            var d = Data(challenge.utf8)
            d.append(pinUTF16LE)
            return Insecure.MD5.hash(data: d).map { String(format: "%02X", $0) }.joined()
        }
        return (md5Hex(pairChallenge), md5Hex(pairChallenge.lowercased()))
    }

    private func acceptLoop(fd: Int32) {
        let (expUpper, expLower) = expectedHashes()
        while !isStopped {
            var caddr = sockaddr_in()
            var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &caddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(fd, $0, &clen)
                }
            }
            if cfd < 0 { break }
            handleClient(cfd: cfd, expUpper: expUpper, expLower: expLower)
        }
    }

    private func handleClient(cfd: Int32, expUpper: String, expLower: String) {
        defer { close(cfd) }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.recv(cfd, &buf, buf.count, 0)
        guard n > 0, let reqStr = String(bytes: buf[0..<n], encoding: .isoLatin1) else { return }
        let firstLine = reqStr.split(separator: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let rawTarget = String(parts[1])

        guard let comps = URLComponents(string: "http://localhost\(rawTarget)"),
              comps.path == "/pair",
              let code = comps.queryItems?.first(where: { $0.name == "pairingcode" })?.value?.uppercased(),
              (code == expUpper || code == expLower) else {
            let resp = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            _ = resp.withCString { Darwin.send(cfd, $0, strlen($0), 0) }
            return
        }

        // Build canonical DMAP cmpa pairing response
        var guidBytes = Data(capacity: 8)
        var idx = pairingGuid.startIndex
        while idx < pairingGuid.endIndex {
            let next = pairingGuid.index(idx, offsetBy: 2)
            if let b = UInt8(pairingGuid[idx..<next], radix: 16) { guidBytes.append(b) }
            idx = next
        }
        var inner = Data()
        inner.append(DMAPCodec.chunk("cmpg", guidBytes))
        inner.append(DMAPCodec.chunk("cmnm", Data("Sonoris".utf8)))
        inner.append(DMAPCodec.chunk("cmty", Data("iPhone".utf8)))
        let body = DMAPCodec.chunk("cmpa", inner)

        let hdr = "HTTP/1.1 200 OK\r\nContent-Type: application/x-dmap-tagged\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var wire = Data(hdr.utf8)
        wire.append(body)
        _ = wire.withUnsafeBytes { Darwin.send(cfd, $0.baseAddress, wire.count, 0) }

        let guid = pairingGuid
        stop()
        onPaired(guid)
    }
}

// MARK: - Native Apple Music DACP Client

final class DACPClient: @unchecked Sendable {
    static let shared = DACPClient()
    static let guidDefaultsKey = "dacpPairingGuid"

    private let lock = NSLock()
    private var musicPort: Int = 0
    private var sessionID: UInt32 = 0
    private var ctrlIntID: UInt32 = 1
    private var databaseID: UInt32 = 0
    private var itemToPersistentID: [UInt32: String] = [:]
    private var playlistNames: [UInt32: String] = [:]
    private var lastMapRefresh = Date.distantPast
    private var lastConnectAttempt = Date.distantPast
    private var pairingSession: DACPPairingSession?

    var onStatusChanged: (@Sendable () -> Void)?

    var pairingGuid: String {
        UserDefaults.standard.string(forKey: Self.guidDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
    }

    var isPaired: Bool { !pairingGuid.isEmpty }

    var isConnected: Bool {
        lock.lock(); defer { lock.unlock() }
        return sessionID != 0 && musicPort > 0
    }

    var activePairingPIN: String? {
        lock.lock(); defer { lock.unlock() }
        return pairingSession?.pin
    }

    // MARK: - Pairing Lifecycle

    func startPairing() -> String? {
        stopPairing()
        let sess = DACPPairingSession { [weak self] newGuid in
            UserDefaults.standard.set(newGuid, forKey: Self.guidDefaultsKey)
            guard let self else { return }
            self.lock.lock()
            self.pairingSession = nil
            self.sessionID = 0
            self.lastConnectAttempt = .distantPast
            self.lock.unlock()
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.45) {
                _ = self.connect(force: true)
                self.onStatusChanged?()
            }
        }
        guard sess.start() else { return nil }
        lock.lock(); pairingSession = sess; lock.unlock()
        onStatusChanged?()
        // Auto-cancel idle pairing ad after 5 minutes
        let pin = sess.pin
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 300) { [weak self] in
            guard let self, self.activePairingPIN == pin else { return }
            self.stopPairing()
        }
        return pin
    }

    func stopPairing() {
        lock.lock()
        let s = pairingSession
        pairingSession = nil
        lock.unlock()
        s?.stop()
        onStatusChanged?()
    }

    func unpair() {
        stopPairing()
        logout()
        UserDefaults.standard.removeObject(forKey: Self.guidDefaultsKey)
        lock.lock()
        musicPort = 0; sessionID = 0; databaseID = 0
        itemToPersistentID.removeAll(); playlistNames.removeAll()
        lock.unlock()
        onStatusChanged?()
    }

    // MARK: - Connection & Session Management

    @discardableResult
    func connect(force: Bool = false) -> Bool {
        let guid = pairingGuid
        guard !guid.isEmpty else { return false }

        lock.lock()
        if !force && sessionID != 0 && musicPort > 0 {
            lock.unlock()
            return true
        }
        if !force && Date().timeIntervalSince(lastConnectAttempt) < 3.0 {
            lock.unlock()
            return false
        }
        lastConnectAttempt = Date()
        var port = force ? 0 : musicPort
        lock.unlock()

        if port == 0 {
            port = LocalMusicDiscoverer().discover(timeout: 2.2)
            guard port > 0 else { return false }
        }

        // Login with saved pairing GUID
        guard let loginRes = DACPTransport.get(port: port, path: "/login?pairing-guid=0x\(guid)", timeoutSec: 3) else {
            // Port may have changed after Music.app restart — rediscover once
            let freshPort = LocalMusicDiscoverer().discover(timeout: 2.2)
            guard freshPort > 0 && freshPort != port,
                  let retry = DACPTransport.get(port: freshPort, path: "/login?pairing-guid=0x\(guid)", timeoutSec: 3),
                  retry.status == 200,
                  let mlid = DMAPCodec.firstAtom(DMAPCodec.parse(retry.body), tag: "mlid") else {
                invalidateSession()
                return false
            }
            return finishLogin(port: freshPort, sid: UInt32(DMAPCodec.readInt(mlid)))
        }

        guard loginRes.status == 200,
              let mlid = DMAPCodec.firstAtom(DMAPCodec.parse(loginRes.body), tag: "mlid") else {
            invalidateSession()
            return false
        }
        return finishLogin(port: port, sid: UInt32(DMAPCodec.readInt(mlid)))
    }

    private func finishLogin(port: Int, sid: UInt32) -> Bool {
        guard sid != 0 else { return false }
        var cid: UInt32 = 1
        if let ciRes = DACPTransport.get(port: port, path: "/ctrl-int?session-id=\(sid)", timeoutSec: 2),
           ciRes.status == 200,
           let miid = DMAPCodec.firstAtom(DMAPCodec.parse(ciRes.body), tag: "miid") {
            let v = UInt32(DMAPCodec.readInt(miid))
            if v > 0 { cid = v }
        }

        var dbid: UInt32 = 0
        if let dbRes = DACPTransport.get(port: port, path: "/databases?session-id=\(sid)", timeoutSec: 2),
           dbRes.status == 200,
           let miid = DMAPCodec.firstAtom(DMAPCodec.parse(dbRes.body), tag: "miid") {
            dbid = UInt32(DMAPCodec.readInt(miid))
        }

        lock.lock()
        musicPort = port
        sessionID = sid
        ctrlIntID = cid
        databaseID = dbid
        lock.unlock()

        refreshLibraryMaps(force: true)
        onStatusChanged?()
        return true
    }

    func logout() {
        lock.lock()
        let port = musicPort, sid = sessionID
        sessionID = 0
        lock.unlock()
        if port > 0 && sid != 0 {
            _ = DACPTransport.get(port: port, path: "/logout?session-id=\(sid)", timeoutSec: 1)
        }
    }

    private func invalidateSession() {
        lock.lock()
        let wasConnected = sessionID != 0
        sessionID = 0
        musicPort = 0
        lock.unlock()
        if wasConnected { onStatusChanged?() }
    }

    /// Executes an authenticated DACP request with 1 automatic reconnect/re-discovery retry on stale session or Music.app restart.
    private func authorizedGet(_ buildPath: (_ cid: UInt32, _ sid: UInt32) -> String) -> DACPHTTPResponse? {
        for attempt in 0..<2 {
            if !connect(force: attempt > 0) { return nil }
            lock.lock()
            let port = musicPort, sid = sessionID, cid = ctrlIntID
            lock.unlock()
            guard port > 0 && sid != 0 else { return nil }
            let path = buildPath(cid, sid)
            if let res = DACPTransport.get(port: port, path: path, timeoutSec: 3) {
                if res.status == 401 || res.status == 403 || res.status == 503 {
                    invalidateSession()
                    continue
                }
                return res
            }
            invalidateSession()
        }
        return nil
    }

    /// Maps DACP 32-bit `dmap.itemid` -> ITLibrary 64-bit hex `dmap.persistentid` (~1.4 ms for 700+ tracks).
    func refreshLibraryMaps(force: Bool = false) {
        lock.lock()
        let dbid = databaseID, port = musicPort, sid = sessionID
        let recent = !force && Date().timeIntervalSince(lastMapRefresh) < 12.0
        lock.unlock()
        guard !recent, dbid > 0, port > 0, sid != 0 else { return }

        var newItems: [UInt32: String] = [:]
        if let res = DACPTransport.get(port: port, path: "/databases/\(dbid)/items?meta=dmap.itemid,dmap.persistentid&session-id=\(sid)", timeoutSec: 3),
           res.status == 200,
           let mlcl = DMAPCodec.firstContainer(DMAPCodec.parse(res.body), tag: "mlcl") {
            newItems.reserveCapacity(mlcl.count)
            for node in mlcl {
                guard case .container("mlit", let fields) = node else { continue }
                if let idData = DMAPCodec.firstAtom(fields, tag: "miid"),
                   let perData = DMAPCodec.firstAtom(fields, tag: "mper") {
                    let iid = UInt32(DMAPCodec.readInt(idData))
                    let pid = String(format: "%016llX", DMAPCodec.readInt(perData))
                    newItems[iid] = pid
                }
            }
        }

        var newPl: [UInt32: String] = [:]
        if let res = DACPTransport.get(port: port, path: "/databases/\(dbid)/containers?meta=dmap.itemid,dmap.itemname&session-id=\(sid)", timeoutSec: 2),
           res.status == 200,
           let mlcl = DMAPCodec.firstContainer(DMAPCodec.parse(res.body), tag: "mlcl") {
            for node in mlcl {
                guard case .container("mlit", let fields) = node else { continue }
                if let idData = DMAPCodec.firstAtom(fields, tag: "miid"),
                   let nmData = DMAPCodec.firstAtom(fields, tag: "minm") {
                    newPl[UInt32(DMAPCodec.readInt(idData))] = DMAPCodec.readString(nmData)
                }
            }
        }

        lock.lock()
        if !newItems.isEmpty { itemToPersistentID = newItems }
        if !newPl.isEmpty { playlistNames = newPl }
        lastMapRefresh = Date()
        lock.unlock()
    }

    // MARK: - Native Queue Operations (Zero AX, Zero Popups, Zero Focus Steal, Works Hidden)

    /// Reads Music.app's real Continue Playing queue directly (~3 ms, works even when Music.app is hidden / drawer closed).
    func readQueue(span: Int = 100) -> DACPQueueSnapshot? {
        guard isPaired else { return nil }
        guard let res = authorizedGet({ cid, sid in
            "/ctrl-int/\(cid)/playqueue-contents?span=\(span)&session-id=\(sid)"
        }), res.status == 200 else { return nil }

        let tree = DMAPCodec.parse(res.body)
        guard let mlcl = DMAPCodec.firstContainer(tree, tag: "mlcl") else { return nil }

        var expectedUpcoming = 0
        var hasManualQueue = false
        var sourceLabel = ""

        if let ceQS = DMAPCodec.firstContainer(mlcl, tag: "ceQS") {
            for node in ceQS {
                guard case .container("mlit", let fields) = node else { continue }
                let kind = DMAPCodec.firstAtom(fields, tag: "ceQk").map(DMAPCodec.readString) ?? ""
                let count = DMAPCodec.firstAtom(fields, tag: "ceQm").map { Int(DMAPCodec.readInt($0)) } ?? 0
                if kind == "upnx" {
                    hasManualQueue = count > 0
                    expectedUpcoming += count
                } else if kind != "hist" && kind != "curr" {
                    expectedUpcoming += count
                    if sourceLabel.isEmpty, let qh = DMAPCodec.firstAtom(fields, tag: "ceQh") {
                        var s = DMAPCodec.readString(qh).trimmingCharacters(in: .whitespacesAndNewlines)
                        if s.lowercased().hasPrefix("from ") { s = String(s.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines) }
                        sourceLabel = s
                    }
                }
            }
        }

        let shuffle = DMAPCodec.firstAtom(tree, tag: "apsm").map { DMAPCodec.readInt($0) != 0 } ?? false
        let repeatMode = DMAPCodec.firstAtom(tree, tag: "aprm").map { Int(DMAPCodec.readInt($0)) } ?? 0

        // Critical macOS 26 behavior: when no upcoming tracks exist (ceQS only has hist + curr),
        // Music.app returns the single currently playing track as an mlit entry. Do NOT treat it as upcoming.
        guard expectedUpcoming > 0 else {
            return DACPQueueSnapshot(sourceLabel: "", hasManualQueue: false, upcoming: [], shuffle: shuffle, repeatMode: repeatMode)
        }

        lock.lock()
        var idMap = itemToPersistentID
        let plMap = playlistNames
        lock.unlock()

        var rawItems: [(itemID: UInt32, plID: UInt32, title: String, artist: String, album: String, dur: Double)] = []
        var missingID = false

        for node in mlcl {
            guard case .container("mlit", let fields) = node else { continue }
            var plID: UInt32 = 0
            var itemID: UInt32 = 0
            if let qs = DMAPCodec.firstAtom(fields, tag: "ceQs"), qs.count >= 16 {
                plID = DMAPCodec.readUInt32(qs, at: 4)
                itemID = DMAPCodec.readUInt32(qs, at: 12)
            }
            if itemID > 0 && idMap[itemID] == nil { missingID = true }
            let title = DMAPCodec.firstAtom(fields, tag: "ceQn").map(DMAPCodec.readString) ?? ""
            let artist = DMAPCodec.firstAtom(fields, tag: "ceQr").map(DMAPCodec.readString) ?? ""
            let album = DMAPCodec.firstAtom(fields, tag: "ceQa").map(DMAPCodec.readString) ?? ""
            let durMs = DMAPCodec.firstAtom(fields, tag: "astm").map { Double(DMAPCodec.readInt($0)) } ?? 0
            if !title.isEmpty || itemID > 0 {
                rawItems.append((itemID, plID, title, artist, album, durMs / 1000.0))
            }
        }

        if missingID {
            refreshLibraryMaps(force: false)
            lock.lock(); idMap = itemToPersistentID; lock.unlock()
        }

        if sourceLabel.isEmpty, let firstPlID = rawItems.first?.plID, firstPlID > 0, let name = plMap[firstPlID] {
            sourceLabel = name
        }

        let upcoming = rawItems.enumerated().map { idx, r in
            DACPQueueItem(
                index: idx,
                itemID: r.itemID,
                playlistID: r.plID,
                persistentID: idMap[r.itemID],
                title: r.title,
                artist: r.artist,
                album: r.album,
                durationSec: r.dur
            )
        }
        return DACPQueueSnapshot(sourceLabel: sourceLabel, hasManualQueue: hasManualQueue, upcoming: upcoming, shuffle: shuffle, repeatMode: repeatMode)
    }

    /// Native in-place drag reorder directly inside Music.app's real Continue Playing queue (~0.9 ms, works hidden).
    /// `fromUpcoming` and `toUpcoming` are 0-based indices in the upcoming track list.
    @discardableResult
    func moveItem(fromUpcoming: Int, toUpcoming: Int) -> Bool {
        guard isPaired, fromUpcoming >= 0, toUpcoming >= 0, fromUpcoming != toUpcoming else { return false }
        let src = fromUpcoming + 1
        let dst = (fromUpcoming > toUpcoming) ? toUpcoming : (toUpcoming + 1)
        guard let res = authorizedGet({ cid, sid in
            "/ctrl-int/\(cid)/playqueue-edit?command=move&edit-params='edit-param.move-pair:\(src),\(dst)'&session-id=\(sid)"
        }) else { return false }
        return res.status == 200 || res.status == 204
    }

    /// Native removal of a track at 0-based `upcomingIndex` directly from Music.app's Continue Playing queue.
    @discardableResult
    func removeItem(upcomingIndex: Int) -> Bool {
        guard isPaired, upcomingIndex >= 0 else { return false }
        let pos = upcomingIndex + 1
        guard let res = authorizedGet({ cid, sid in
            "/ctrl-int/\(cid)/playqueue-edit?command=remove&items=\(pos)&session-id=\(sid)"
        }) else { return false }
        return res.status == 200 || res.status == 204
    }

    /// Native jump to a track at 0-based `upcomingIndex` directly in Music.app's Continue Playing queue.
    @discardableResult
    func jumpToItem(upcomingIndex: Int) -> Bool {
        guard isPaired, upcomingIndex >= 0 else { return false }
        let pos = upcomingIndex + 1
        guard let res = authorizedGet({ cid, sid in
            "/ctrl-int/\(cid)/playqueue-edit?command=playnow&index=\(pos)&session-id=\(sid)"
        }) else { return false }
        return res.status == 200 || res.status == 204
    }

    /// Native silent clear of Music.app's upcoming queue (keeps currently playing track playing uninterrupted).
    @discardableResult
    func clearUpcoming() -> Bool {
        guard isPaired else { return false }
        let r1 = authorizedGet { cid, sid in
            "/ctrl-int/\(cid)/playqueue-edit?command=clear&mode=0x6d61696e&session-id=\(sid)"
        }
        _ = authorizedGet { cid, sid in
            "/ctrl-int/\(cid)/playqueue-edit?command=clear&mode=0x75706e78&session-id=\(sid)"
        }
        return r1?.status == 200 || r1?.status == 204
    }
}
