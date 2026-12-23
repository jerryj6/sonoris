import Foundation
import CoreGraphics
import CoreMedia
import CoreAudio
import AudioToolbox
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
/// - `/ws-audio-aac`: 48 kHz stereo hardware AAC-LC (192 kbps) in 106.7 ms fMP4 fragments for ManagedMediaSource/MSE
/// - `/ws-audio`:     48 kHz stereo IMA-ADPCM (384 kbps, 20 ms packets) fallback
/// - `/stream`:       48 kHz / 24-bit WAV (2304 kbps lossless)
final class AudioStreamer: NSObject, @unchecked Sendable, SCStreamOutput, SCStreamDelegate {
    static let shared = AudioStreamer()
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "sonoris.audio", qos: .userInteractive)
    private let guardQueue = DispatchQueue(label: "sonoris.muteguard", qos: .userInitiated)
    private var wavClients: [UUID: AsyncStream<Data>.Continuation] = [:]
    private var adpcmClients: [UUID: AsyncStream<Data>.Continuation] = [:]
    private var aacClients: [UUID: AsyncStream<Data>.Continuation] = [:]
    private let aacEncoder = AACFMP4Encoder()
    private var stream: SCStream?
    private var demoTimer: DispatchSourceTimer?, keepaliveTimer: DispatchSourceTimer?
    private var isCapturing = false
    private var isDemoCapture = false
    private let packetFrames = 960 // 20ms @ 48 kHz
    private var pcmAccum: [Int16] = []
    private var stL = IMAState(), stR = IMAState()
    private var seq: UInt32 = 0
    private var aacSeq: UInt32 = 0
    private var lastAudioAt = CFAbsoluteTimeGetCurrent()
    private var lastSCAt: CFAbsoluteTime = 0
    private var lastPacketAt: CFAbsoluteTime = 0
    private var lastIntervalMs: Double = 0
    private var scGapsOver45ms: UInt64 = 0
    private var scMaxGapMs: Double = 0
    private var scSampleRate: Double = 48_000
    private var packetsSent: UInt64 = 0, packetsDropped: UInt64 = 0
    private var aacFragsSent: UInt64 = 0
    private var preStreamMacVolume: Int? = nil
    private var preStreamMacMuted: Bool? = nil
    private var guardedDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var devVolBlock: AudioObjectPropertyListenerBlock?
    private var devMuteBlock: AudioObjectPropertyListenerBlock?
    private var sysOutBlock: AudioObjectPropertyListenerBlock?
    private var debugEvents: [[String: Any]] = []
    private let debugLogURL: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Sonoris", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("stream-debug.jsonl")
    }()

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

    var activeClientCount: Int { lock.lock(); defer { lock.unlock() }; return wavClients.count + adpcmClients.count + aacClients.count }

    func logDebugEvent(_ source: String, _ event: String, extra: [String: Any] = [:]) {
        var row: [String: Any] = ["ts": Int64(Date().timeIntervalSince1970 * 1000), "src": source, "ev": event]
        for (k, v) in extra { row[k] = v }
        lock.lock()
        debugEvents.append(row)
        if debugEvents.count > 250 { debugEvents.removeFirst(debugEvents.count - 250) }
        lock.unlock()
        if let d = try? JSONSerialization.data(withJSONObject: row), var line = String(data: d, encoding: .utf8) {
            line.append("\n")
            let url = debugLogURL
            guardQueue.async {
                if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                   let sz = attrs[.size] as? UInt64, sz > 512_000 {
                    try? FileManager.default.removeItem(at: url)
                }
                if let fh = try? FileHandle(forWritingTo: url) {
                    _ = try? fh.seekToEnd(); fh.write(Data(line.utf8)); try? fh.close()
                } else {
                    try? Data(line.utf8).write(to: url, options: .atomic)
                }
            }
        }
    }

    func recordClientLogs(_ events: [[String: Any]]) {
        for e in events.prefix(60) {
            var copy = e
            let ev = (copy.removeValue(forKey: "ev") as? String) ?? (copy.removeValue(forKey: "type") as? String) ?? "client"
            logDebugEvent("client", ev, extra: copy)
        }
    }

    func debugReport() -> [String: Any] {
        lock.lock(); let evs = debugEvents; lock.unlock()
        return ["stats": stats(), "logPath": debugLogURL.path, "events": evs]
    }

    func stats() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return [
            "active": isCapturing, "wavClients": wavClients.count, "wsClients": adpcmClients.count,
            "aacClients": aacClients.count, "aacSupported": aacEncoder != nil,
            "clients": wavClients.count + adpcmClients.count + aacClients.count,
            "packetsSent": packetsSent, "aacFragsSent": aacFragsSent,
            "packetsDropped": packetsDropped, "lastPacketIntervalMs": (lastIntervalMs * 10).rounded() / 10,
            "scGapsOver45ms": scGapsOver45ms, "scMaxGapMs": (scMaxGapMs * 10).rounded() / 10,
            "scSampleRate": scSampleRate, "aacAvgEncodeMs": aacEncoder?.avgEncodeMs ?? 0,
            "macMuteLocked": preStreamMacVolume != nil,
            "format": "48 kHz Stereo AAC-LC fMP4 (192 kbps)", "wavFormat": "48 kHz / 24-bit Lossless WAV (2304 kbps)",
            "bitrateKbps": 192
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
            logDebugEvent("server", "sub_adpcm", extra: ["demo": demoMode])
            if start { Task { await self.startCapture(demoMode: demoMode) } }
        }
        return (id, s)
    }

    /// Subscribes to hardware-encoded 48 kHz Stereo AAC-LC fMP4 stream.
    /// Frame 0 is the raw `ftyp+moov` init segment; subsequent frames are 106.7 ms `moof+mdat` fragments.
    func subscribeAAC(demoMode: Bool) -> (id: UUID, stream: AsyncStream<Data>) {
        let id = UUID()
        let s = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(64)) { c in
            if let enc = aacEncoder { c.yield(enc.initSegment) }
            lock.lock(); aacClients[id] = c; let start = !isCapturing; lock.unlock()
            c.onTermination = { [weak self] _ in self?.unsubscribe(id) }
            logDebugEvent("server", "sub_aac", extra: ["demo": demoMode, "initBytes": aacEncoder?.initSegment.count ?? 0])
            if start { Task { await self.startCapture(demoMode: demoMode) } }
        }
        return (id, s)
    }

    func unsubscribe(_ id: UUID) {
        lock.lock()
        wavClients.removeValue(forKey: id); adpcmClients.removeValue(forKey: id); aacClients.removeValue(forKey: id)
        let empty = wavClients.isEmpty && adpcmClients.isEmpty && aacClients.isEmpty
        lock.unlock()
        if empty { Task { await stopCapture() } }
    }

    private func broadcastAAC(_ frags: [Data]) {
        guard !frags.isEmpty else { return }
        lock.lock(); let targets = Array(aacClients.values); aacFragsSent += UInt64(frags.count); lock.unlock()
        for f in frags {
            for c in targets { if case .dropped = c.yield(f) { lock.lock(); packetsDropped += 1; lock.unlock() } }
        }
    }

    // MARK: - Hard Mac Mute Lock via CoreAudio Property Listener

    private func enforceMacZeroLocked() {
        _ = MusicController.shared.setSystemMute(true)
        _ = MusicController.shared.setSystemVolume(0)
    }

    private func installMacMuteGuard() {
        removeMacMuteGuard()
        let dev = MusicController.shared.defaultOutputDeviceID()
        guard dev != AudioDeviceID(kAudioObjectUnknown) else { return }
        guardedDeviceID = dev
        var volAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var muteAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var sysAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

        let enforceBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.lock.lock(); let active = self.isCapturing && !self.isDemoCapture; lock.unlock()
            guard active else { return }
            if let sv = MusicController.shared.systemVolume(), !sv.muted || sv.volume > 0 {
                self.enforceMacZeroLocked()
                self.logDebugEvent("server", "mute_guard_reasserted", extra: ["attemptedVol": sv.volume, "attemptedMute": sv.muted])
            }
        }
        let routeBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.lock.lock(); let active = self.isCapturing && !self.isDemoCapture; lock.unlock()
            guard active else { return }
            self.enforceMacZeroLocked()
            self.installMacMuteGuard()
        }
        devVolBlock = enforceBlock; devMuteBlock = enforceBlock; sysOutBlock = routeBlock
        AudioObjectAddPropertyListenerBlock(dev, &volAddr, guardQueue, enforceBlock)
        AudioObjectAddPropertyListenerBlock(dev, &muteAddr, guardQueue, enforceBlock)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &sysAddr, guardQueue, routeBlock)
    }

    private func removeMacMuteGuard() {
        let dev = guardedDeviceID
        if dev != AudioDeviceID(kAudioObjectUnknown) {
            if let b = devVolBlock {
                var volAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
                AudioObjectRemovePropertyListenerBlock(dev, &volAddr, guardQueue, b)
            }
            if let b = devMuteBlock {
                var muteAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
                AudioObjectRemovePropertyListenerBlock(dev, &muteAddr, guardQueue, b)
            }
        }
        if let b = sysOutBlock {
            var sysAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &sysAddr, guardQueue, b)
        }
        guardedDeviceID = AudioDeviceID(kAudioObjectUnknown)
        devVolBlock = nil; devMuteBlock = nil; sysOutBlock = nil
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
        isCapturing = true; isDemoCapture = demoMode
        lastAudioAt = CFAbsoluteTimeGetCurrent(); lastSCAt = 0; scGapsOver45ms = 0; scMaxGapMs = 0
        pcmAccum.removeAll(keepingCapacity: true); stL = IMAState(); stR = IMAState()
        aacEncoder?.reset()
        let shouldLockMac = !demoMode && preStreamMacVolume == nil
        lock.unlock()
        if shouldLockMac {
            let snap = await Task.detached(priority: .userInitiated) { () -> (Int, Bool) in
                let prev = MusicController.shared.systemVolume() ?? (50, false)
                _ = MusicController.shared.setSystemMute(true)
                _ = MusicController.shared.setSystemVolume(0)
                return prev
            }.value
            lock.lock()
            if isCapturing && preStreamMacVolume == nil {
                preStreamMacVolume = snap.0
                preStreamMacMuted = snap.1
            }
            lock.unlock()
            guardQueue.async { self.installMacMuteGuard() }
            logDebugEvent("server", "mac_mute_locked", extra: ["savedVol": snap.0, "savedMute": snap.1])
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
        let silenceF32 = [Float](repeating: 0, count: packetFrames * 2)
        let silence24 = Data(count: packetFrames * 6)
        var wasIdle = false
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(demo ? 0 : 120), repeating: .milliseconds(20), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let active = self.isCapturing, idle = CFAbsoluteTimeGetCurrent() - self.lastAudioAt
            let needWS = !self.adpcmClients.isEmpty, needWAV = !self.wavClients.isEmpty, needAAC = !self.aacClients.isEmpty
            if !demo && idle <= 0.12 { wasIdle = false; self.lock.unlock(); return }
            let enteringIdle = !demo && !wasIdle
            if enteringIdle {
                wasIdle = true
                self.pcmAccum.removeAll(keepingCapacity: true)
            }
            let prevL = self.stL.pred, prevR = self.stR.pred
            self.lock.unlock()
            guard active else { return }
            if needAAC, let enc = self.aacEncoder {
                let frags = enc.feed(interleavedStereo: silenceF32)
                if !frags.isEmpty { self.broadcastAAC(frags) }
            }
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
        if !force && (!wavClients.isEmpty || !adpcmClients.isEmpty || !aacClients.isEmpty) { lock.unlock(); return }
        let sc = stream; stream = nil
        let dt = demoTimer; demoTimer = nil
        let kt = keepaliveTimer; keepaliveTimer = nil
        let restoreVol = preStreamMacVolume; preStreamMacVolume = nil
        let restoreMute = preStreamMacMuted; preStreamMacMuted = nil
        isCapturing = false; pcmAccum.removeAll(keepingCapacity: false)
        lock.unlock()
        dt?.cancel(); kt?.cancel()
        guardQueue.sync { self.removeMacMuteGuard() }
        if let sc { try? await sc.stopCapture() }
        if let vol = restoreVol {
            let wasMuted = restoreMute ?? false
            logDebugEvent("server", "mac_mute_restored", extra: ["vol": vol, "muted": wasMuted])
            Task.detached(priority: .userInitiated) {
                if vol > 0 { _ = MusicController.shared.setSystemVolume(vol) }
                _ = MusicController.shared.setSystemMute(wasMuted)
            }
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

        let nowSC = CFAbsoluteTimeGetCurrent()
        lock.lock()
        if lastSCAt > 0 {
            let gapMs = (nowSC - lastSCAt) * 1000
            if gapMs > scMaxGapMs { scMaxGapMs = gapMs }
            if gapMs > 45 { scGapsOver45ms += 1 }
        }
        let logGap = lastSCAt > 0 && (nowSC - lastSCAt) * 1000 > 65
        let gapVal = lastSCAt > 0 ? ((nowSC - lastSCAt) * 10000).rounded() / 10 : 0
        lastSCAt = nowSC; lastAudioAt = nowSC; scSampleRate = asbd.mSampleRate
        let needWAV = !wavClients.isEmpty, needWS = !adpcmClients.isEmpty, needAAC = !aacClients.isEmpty
        lock.unlock()
        if logGap { logDebugEvent("server", "sc_gap", extra: ["gapMs": gapVal, "frames": frames, "sr": asbd.mSampleRate]) }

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
        if needAAC || needWS {
            let srcRate = asbd.mSampleRate > 1000 ? asbd.mSampleRate : 48_000
            let f32: [Float]
            if abs(srcRate - 48_000) < 10 {
                var arr = [Float](repeating: 0, count: frames * 2)
                for i in 0..<frames {
                    let (lf, rf) = samplePair(i)
                    arr[i * 2] = max(-1, min(1, lf))
                    arr[i * 2 + 1] = max(-1, min(1, rf))
                }
                f32 = arr
            } else {
                let ratio = srcRate / 48_000
                let outFrames = max(1, Int((Double(frames) / ratio).rounded()))
                var arr = [Float](repeating: 0, count: outFrames * 2)
                for i in 0..<outFrames {
                    let pos = Double(i) * ratio
                    let i0 = min(frames - 1, Int(pos)), i1 = min(frames - 1, i0 + 1)
                    let frac = Float(pos - Double(i0))
                    let (l0, r0) = samplePair(i0), (l1, r1) = samplePair(i1)
                    arr[i * 2] = max(-1, min(1, l0 + (l1 - l0) * frac))
                    arr[i * 2 + 1] = max(-1, min(1, r0 + (r1 - r0) * frac))
                }
                f32 = arr
            }
            if needAAC, let enc = aacEncoder {
                let frags = enc.feed(interleavedStereo: f32)
                if !frags.isEmpty { broadcastAAC(frags) }
            }
            if needWS {
                var s16 = [Int16](repeating: 0, count: f32.count)
                for i in 0..<f32.count { s16[i] = Int16((Double(f32[i]) * 32_767).rounded()) }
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
