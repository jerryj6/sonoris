import Foundation
import CoreGraphics
import CoreMedia
import ScreenCaptureKit
import FlyingSocks

private struct IMAState {
    var pred: Int32 = 0
    var idx: Int32 = 0
    static let step: [Int32] = [
        7,8,9,10,11,12,13,14,16,17,19,21,23,25,28,31,34,37,41,45,50,55,60,66,73,80,88,97,107,118,130,143,
        157,173,190,209,230,253,279,307,337,371,408,449,494,544,598,658,724,796,876,963,1060,1166,1282,1411,
        1552,1707,1878,2066,2272,2499,2749,3024,3327,3660,4026,4428,4871,5358,5894,6484,7132,7845,8630,9493,
        10442,11487,12635,13899,15289,16818,18500,20350,22385,24623,27086,29794,32767
    ]
    static let delta: [Int32] = [-1,-1,-1,-1,2,4,6,8,-1,-1,-1,-1,2,4,6,8]

    mutating func encode(_ sample: Int16) -> UInt8 {
        var diff = Int32(sample) - pred
        var code: Int32 = 0
        if diff < 0 { code = 8; diff = -diff }
        let s = Self.step[Int(idx)]
        var vpdiff = s >> 3
        if diff >= s { code |= 4; diff -= s; vpdiff += s }
        if diff >= (s >> 1) { code |= 2; diff -= s >> 1; vpdiff += s >> 1 }
        if diff >= (s >> 2) { code |= 1; vpdiff += s >> 2 }
        pred += (code & 8) != 0 ? -vpdiff : vpdiff
        pred = max(-32768, min(32767, pred))
        idx = max(0, min(88, idx + Self.delta[Int(code)]))
        return UInt8(code & 0xF)
    }
}

/// Captures Music.app audio via ScreenCaptureKit:
/// - `/ws-audio`: 48 kHz stereo IMA-ADPCM (4:1 compressed, 384 kbps, 20ms packets)
/// - `/stream`:   48 kHz / 24-bit WAV (2304 kbps lossless)
final class AudioStreamer: NSObject, @unchecked Sendable, SCStreamOutput, SCStreamDelegate {
    static let shared = AudioStreamer()
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "sonoris.audio", qos: .userInteractive)
    private var wavClients: [UUID: AsyncStream<Data>.Continuation] = [:]
    private var adpcmClients: [UUID: AsyncStream<Data>.Continuation] = [:]
    private var stream: SCStream?
    private var demoTimer: DispatchSourceTimer?, keepaliveTimer: DispatchSourceTimer?
    private var isCapturing = false
    private let packetFrames = 960 // 20ms @ 48 kHz
    private var pcmAccum: [Int16] = []
    private var stL = IMAState(), stR = IMAState()
    private var seq: UInt32 = 0
    private var lastAudioAt = CFAbsoluteTimeGetCurrent()
    private var lastPacketAt: CFAbsoluteTime = 0
    private var lastIntervalMs: Double = 0
    private var packetsSent: UInt64 = 0, packetsDropped: UInt64 = 0
    private var preStreamMacMuted: Bool? = nil

    static func hasPermission() -> Bool { CGPreflightScreenCaptureAccess() }
    @discardableResult static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    static func wavHeader48k24BitStereo() -> Data {
        var d = Data(capacity: 44)
        func u32(_ v: UInt32) { var le = v.littleEndian; d.append(Data(bytes: &le, count: 4)) }
        func u16(_ v: UInt16) { var le = v.littleEndian; d.append(Data(bytes: &le, count: 2)) }
        let sz: UInt32 = 0x7FFF_F000
        d.append(contentsOf: "RIFF".utf8); u32(sz + 36); d.append(contentsOf: "WAVEfmt ".utf8)
        u32(16); u16(1); u16(2); u32(48_000); u32(288_000); u16(6); u16(24)
        d.append(contentsOf: "data".utf8); u32(sz)
        return d
    }

    var activeClientCount: Int { lock.lock(); defer { lock.unlock() }; return wavClients.count + adpcmClients.count }

    func stats() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return [
            "active": isCapturing, "wavClients": wavClients.count, "wsClients": adpcmClients.count,
            "clients": wavClients.count + adpcmClients.count, "packetsSent": packetsSent,
            "packetsDropped": packetsDropped, "lastPacketIntervalMs": (lastIntervalMs * 10).rounded() / 10,
            "format": "48 kHz Stereo Low-Latency Stream (384 kbps)", "wavFormat": "48 kHz / 24-bit Lossless WAV (2304 kbps)",
            "bitrateKbps": 384
        ]
    }

    func subscribe(demoMode: Bool) -> (id: UUID, stream: AsyncStream<Data>) {
        let id = UUID()
        let s = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(64)) { c in
            c.yield(Self.wavHeader48k24BitStereo())
            lock.lock(); wavClients[id] = c; let start = !isCapturing; lock.unlock()
            c.onTermination = { [weak self] _ in self?.unsubscribe(id) }
            if start { Task { await self.startCapture(demoMode: demoMode) } }
        }
        return (id, s)
    }

    func subscribeADPCM(demoMode: Bool) -> (id: UUID, stream: AsyncStream<Data>) {
        let id = UUID()
        let s = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(128)) { c in
            lock.lock(); adpcmClients[id] = c; let start = !isCapturing; lock.unlock()
            c.onTermination = { [weak self] _ in self?.unsubscribe(id) }
            if start { Task { await self.startCapture(demoMode: demoMode) } }
        }
        return (id, s)
    }

    func unsubscribe(_ id: UUID) {
        lock.lock()
        wavClients.removeValue(forKey: id); adpcmClients.removeValue(forKey: id)
        let empty = wavClients.isEmpty && adpcmClients.isEmpty
        lock.unlock()
        if empty { Task { await stopCapture() } }
    }

    private func broadcastWAV(_ d: Data) {
        lock.lock(); let targets = Array(wavClients.values); lock.unlock()
        for c in targets { if case .dropped = c.yield(d) { lock.lock(); packetsDropped += 1; lock.unlock() } }
    }

    private func emitADPCM(_ stereo: ArraySlice<Int16>) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let sNum = seq; seq &+= 1
        if lastPacketAt > 0 { lastIntervalMs = (now - lastPacketAt) * 1000 }
        lastPacketAt = now; packetsSent += 1
        var l = stL, r = stR
        let lPred = Int16(max(-32768, min(32767, l.pred))), lIdx = UInt8(max(0, min(88, l.idx)))
        let rPred = Int16(max(-32768, min(32767, r.pred))), rIdx = UInt8(max(0, min(88, r.idx)))
        let frames = stereo.count / 2
        var pkt = Data(count: 12 + frames)
        pkt.withUnsafeMutableBytes { raw in
            guard let p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            raw.storeBytes(of: sNum.littleEndian, toByteOffset: 0, as: UInt32.self)
            raw.storeBytes(of: lPred.littleEndian, toByteOffset: 4, as: Int16.self); p[6] = lIdx; p[7] = 0
            raw.storeBytes(of: rPred.littleEndian, toByteOffset: 8, as: Int16.self); p[10] = rIdx; p[11] = 0
            let base = stereo.startIndex
            for i in 0..<frames {
                let ln = l.encode(stereo[base + i * 2])
                let rn = r.encode(stereo[base + i * 2 + 1])
                p[12 + i] = ln | (rn << 4)
            }
        }
        stL = l; stR = r
        let targets = Array(adpcmClients.values)
        lock.unlock()
        for c in targets { if case .dropped = c.yield(pkt) { lock.lock(); packetsDropped += 1; lock.unlock() } }
    }

    private func pushPCM16(_ samples: [Int16]) {
        lock.lock()
        pcmAccum.append(contentsOf: samples)
        let stride = packetFrames * 2
        let fullCount = (pcmAccum.count / stride) * stride
        var chunks: [[Int16]] = []
        if fullCount > 0 {
            chunks.reserveCapacity(fullCount / stride)
            var off = 0
            while off < fullCount {
                chunks.append(Array(pcmAccum[off..<(off + stride)]))
                off += stride
            }
            pcmAccum.removeFirst(fullCount)
        }
        lock.unlock()
        for ch in chunks { emitADPCM(ch[...]) }
    }

    private func startCapture(demoMode: Bool) async {
        lock.lock()
        if isCapturing { lock.unlock(); return }
        isCapturing = true; lastAudioAt = CFAbsoluteTimeGetCurrent()
        pcmAccum.removeAll(keepingCapacity: true); stL = IMAState(); stR = IMAState()
        let shouldMuteMac = !demoMode && preStreamMacMuted == nil
        lock.unlock()
        if shouldMuteMac {
            let wasMuted = await Task.detached(priority: .userInitiated) {
                let prev = MusicController.shared.systemVolume()?.muted ?? false
                _ = MusicController.shared.setSystemMute(true)
                return prev
            }.value
            lock.lock()
            if isCapturing && preStreamMacMuted == nil { preStreamMacMuted = wasMuted }
            lock.unlock()
        }
        startTimers(demo: demoMode)
        if demoMode { return }
        guard Self.hasPermission() else { _ = Self.requestPermission(); await stopCapture(force: true); return }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let musicApps = content.applications.filter { $0.bundleIdentifier == "com.apple.Music" }
            let filter: SCContentFilter
            if let display = content.displays.first {
                filter = musicApps.isEmpty
                    ? SCContentFilter(display: display, excludingWindows: [])
                    : SCContentFilter(display: display, including: musicApps, exceptingWindows: [])
            } else if let win = content.windows.first(where: { $0.owningApplication?.bundleIdentifier == "com.apple.Music" }) ?? content.windows.first {
                filter = SCContentFilter(desktopIndependentWindow: win)
                NSLog("[Sonoris] AudioStreamer using window fallback (no active display)")
            } else { await stopCapture(force: true); return }
            let cfg = SCStreamConfiguration()
            cfg.capturesAudio = true; cfg.excludesCurrentProcessAudio = true
            cfg.sampleRate = 48_000; cfg.channelCount = 2; cfg.width = 2; cfg.height = 2
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            let sc = SCStream(filter: filter, configuration: cfg, delegate: self)
            try sc.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
            try await sc.startCapture()
            lock.lock(); stream = sc; lock.unlock()
        } catch {
            NSLog("[Sonoris] AudioStreamer start failed: \(error)")
            await stopCapture(force: true)
        }
    }

    private func startTimers(demo: Bool) {
        let silence16 = [Int16](repeating: 0, count: packetFrames * 2)
        let silence24 = Data(count: packetFrames * 6)
        var wasIdle = false
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(demo ? 0 : 120), repeating: .milliseconds(20), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let active = self.isCapturing, idle = CFAbsoluteTimeGetCurrent() - self.lastAudioAt
            let needWS = !self.adpcmClients.isEmpty, needWAV = !self.wavClients.isEmpty
            if !demo && idle <= 0.12 { wasIdle = false; self.lock.unlock(); return }
            let enteringIdle = !demo && !wasIdle
            if enteringIdle {
                wasIdle = true
                self.pcmAccum.removeAll(keepingCapacity: true)
            }
            let prevL = self.stL.pred, prevR = self.stR.pred
            self.lock.unlock()
            guard active else { return }
            if needWS {
                if enteringIdle && (abs(prevL) > 32 || abs(prevR) > 32) {
                    var ramp = [Int16](repeating: 0, count: self.packetFrames * 2)
                    let n = min(192, self.packetFrames)
                    for i in 0..<n {
                        let g = Double(n - 1 - i) / Double(n)
                        ramp[i * 2] = Int16(max(-32768, min(32767, Int((Double(prevL) * g).rounded()))))
                        ramp[i * 2 + 1] = Int16(max(-32768, min(32767, Int((Double(prevR) * g).rounded()))))
                    }
                    self.emitADPCM(ramp[...])
                } else {
                    self.emitADPCM(silence16[...])
                }
            }
            if needWAV { self.broadcastWAV(silence24) }
        }
        lock.lock()
        keepaliveTimer?.cancel(); demoTimer?.cancel()
        if demo { demoTimer = t } else { keepaliveTimer = t }
        lock.unlock()
        t.resume()
    }

    func stopCapture(force: Bool = false) async {
        lock.lock()
        if !force && (!wavClients.isEmpty || !adpcmClients.isEmpty) { lock.unlock(); return }
        let sc = stream; stream = nil
        let dt = demoTimer; demoTimer = nil
        let kt = keepaliveTimer; keepaliveTimer = nil
        let restoreMute = preStreamMacMuted; preStreamMacMuted = nil
        isCapturing = false; pcmAccum.removeAll(keepingCapacity: false)
        lock.unlock()
        dt?.cancel(); kt?.cancel()
        if let sc { try? await sc.stopCapture() }
        if let wasMuted = restoreMute, !wasMuted {
            Task.detached(priority: .utility) { _ = MusicController.shared.setSystemMute(false) }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, CMSampleBufferDataIsReady(sb),
              let fd = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee,
              (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0 else { return }
        let frames = CMSampleBufferGetNumSamples(sb); guard frames > 0 else { return }
        var bb: CMBlockBuffer?; var needed = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: &needed, bufferListOut: nil, bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: &bb)
        guard needed > 0 else { return }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: needed, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let abl = raw.assumingMemoryBound(to: AudioBufferList.self)
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: nil, bufferListOut: abl, bufferListSize: needed, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &bb) == noErr else { return }
        let bufs = UnsafeMutableAudioBufferListPointer(abl)
        let nonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        guard !bufs.isEmpty else { return }

        lock.lock(); lastAudioAt = CFAbsoluteTimeGetCurrent()
        let needWAV = !wavClients.isEmpty, needWS = !adpcmClients.isEmpty
        lock.unlock()

        func samplePair(_ i: Int) -> (Float, Float) {
            if nonInterleaved && bufs.count >= 2,
               let l = bufs[0].mData?.assumingMemoryBound(to: Float.self),
               let r = bufs[1].mData?.assumingMemoryBound(to: Float.self) { return (l[i], r[i]) }
            if let s = bufs[0].mData?.assumingMemoryBound(to: Float.self) {
                let ch = Int(max(1, asbd.mChannelsPerFrame))
                return (s[i * ch], ch > 1 ? s[i * ch + 1] : s[i * ch])
            }
            return (0, 0)
        }

        if needWAV {
            var d = Data(count: frames * 6)
            d.withUnsafeMutableBytes { out in
                guard let dst = out.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for i in 0..<frames {
                    let (lf, rf) = samplePair(i)
                    for (off, f) in [(0, lf), (3, rf)] {
                        let u = UInt32(bitPattern: Int32((Double(max(-1, min(1, f))) * 8_388_607).rounded()))
                        dst[i * 6 + off] = UInt8(truncatingIfNeeded: u)
                        dst[i * 6 + off + 1] = UInt8(truncatingIfNeeded: u >> 8)
                        dst[i * 6 + off + 2] = UInt8(truncatingIfNeeded: u >> 16)
                    }
                }
            }
            broadcastWAV(d)
        }
        if needWS {
            let srcRate = asbd.mSampleRate > 1000 ? asbd.mSampleRate : 48_000
            if abs(srcRate - 48_000) < 10 {
                var s16 = [Int16](repeating: 0, count: frames * 2)
                for i in 0..<frames {
                    let (lf, rf) = samplePair(i)
                    s16[i * 2] = Int16((Double(max(-1, min(1, lf))) * 32_767).rounded())
                    s16[i * 2 + 1] = Int16((Double(max(-1, min(1, rf))) * 32_767).rounded())
                }
                pushPCM16(s16)
            } else {
                let ratio = srcRate / 48_000
                let outFrames = max(1, Int((Double(frames) / ratio).rounded()))
                var s16 = [Int16](repeating: 0, count: outFrames * 2)
                for i in 0..<outFrames {
                    let pos = Double(i) * ratio
                    let i0 = min(frames - 1, Int(pos)), i1 = min(frames - 1, i0 + 1)
                    let frac = Float(pos - Double(i0))
                    let (l0, r0) = samplePair(i0), (l1, r1) = samplePair(i1)
                    let lf = l0 + (l1 - l0) * frac, rf = r0 + (r1 - r0) * frac
                    s16[i * 2] = Int16((Double(max(-1, min(1, lf))) * 32_767).rounded())
                    s16[i * 2 + 1] = Int16((Double(max(-1, min(1, rf))) * 32_767).rounded())
                }
                pushPCM16(s16)
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("[Sonoris] AudioStreamer stopped: \(error)")
        Task { await stopCapture() }
    }
}

struct AudioChunkByteSequence: AsyncBufferedSequence, Sendable {
    typealias Element = UInt8
    private let stream: AsyncStream<Data>
    init(stream: AsyncStream<Data>) { self.stream = stream }
    func makeAsyncIterator() -> AsyncIterator { AsyncIterator(iterator: stream.makeAsyncIterator()) }
    struct AsyncIterator: AsyncBufferedIteratorProtocol {
        typealias Buffer = Data
        var iterator: AsyncStream<Data>.AsyncIterator
        mutating func nextBuffer(suggested count: Int) async throws -> Data? { await iterator.next() }
        mutating func next() async throws -> UInt8? { nil }
    }
}
