import Foundation
import CoreGraphics
import CoreMedia
import CoreAudio
import AudioToolbox
import ScreenCaptureKit
import FlyingSocks
import os
import Synchronization

/// Captures Music.app audio via ScreenCaptureKit at native hardware sample rate (44.1 / 48 / 88.2 / 96 / 176.4 / 192 kHz):
/// - `/ws-audio-alac`:     24-bit Stereo Bit-Exact Apple Lossless (ALAC) in ISO BMFF fMP4 (iOS Safari ManagedMediaSource)
/// - `/ws-audio-flac`:     24-bit Stereo Bit-Exact Lossless FLAC (`fLaC`) in ISO BMFF fMP4 (iOS Safari / Chrome MSE)
/// - `/ws-audio-pcm`:      48 kHz 16-bit Stereo Uncompressed Lossless PCM fallback (AudioWorklet / WebAudio)
/// - `/stream`:            48 kHz 24-bit Stereo Uncompressed Lossless WAV fallback
/// Strictly lossless only — zero lossy codecs.
final class AudioStreamer: NSObject, @unchecked Sendable, SCStreamOutput, SCStreamDelegate {
    static let shared = AudioStreamer()
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "sonoris.audio", qos: .userInteractive)
    private let guardQueue = DispatchQueue(label: "sonoris.muteguard", qos: .userInitiated)

    private struct StreamClient {
        let deviceID: String?
        let cont: AsyncStream<Data>.Continuation
    }

    private var wavClients: [UUID: StreamClient] = [:]
    private var pcmClients: [UUID: StreamClient] = [:]
    private var alacClients: [UUID: StreamClient] = [:]
    private var flacClients: [UUID: StreamClient] = [:]
    // Lock-free atomic client flag + preallocated SPSC float32 ring for zero-allocation HAL ingestion!
    private let fastState = OSAllocatedUnfairLock(initialState: (clients: 0, drainScheduled: false, sr: 48_000.0))
    private let halRingCap = 65_536 // power of 2 interleaved floats (32,768 stereo frames = 682 ms @ 48 kHz)
    private lazy var halRingBuf: UnsafeMutablePointer<Float> = {
        let p = UnsafeMutablePointer<Float>.allocate(capacity: 65_536)
        p.initialize(repeating: 0, count: 65_536)
        return p
    }()
    private let halWr = Atomic<Int>(0)
    private let halRd = Atomic<Int>(0)
    private var halDrainScratch: [Float] = [Float](repeating: 0, count: 8192)

    var onClientCountChanged: (@Sendable (Int) -> Void)?
    private var alacEncoder = LosslessFMP4Encoder(codec: .alac, sampleRate: 48_000)
    private var flacEncoder = LosslessFMP4Encoder(codec: .flac, sampleRate: 48_000)
    private var activeSampleRate: Int = 48_000
    private var stream: SCStream?
    private var demoTimer: DispatchSourceTimer?, keepaliveTimer: DispatchSourceTimer?
    private var isCapturing = false
    private var isDemoCapture = false
    private let packetFrames = 960 // 20ms @ 48 kHz
    private var pcmAccum: [Int16] = []
    private var seq: UInt32 = 0
    private var lastAudioAt = CFAbsoluteTimeGetCurrent()
    private var lastSCAt: CFAbsoluteTime = 0
    private var lastPacketAt: CFAbsoluteTime = 0
    private var lastIntervalMs: Double = 0
    private var scGapsOver45ms: UInt64 = 0
    private var scMaxGapMs: Double = 0
    private var scSampleRate: Double = 48_000
    private var packetsSent: UInt64 = 0, packetsDropped: UInt64 = 0
    private var alacFragsSent: UInt64 = 0, flacFragsSent: UInt64 = 0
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

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    static func hasPermission() -> Bool { CGPreflightScreenCaptureAccess() }
    @discardableResult static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    static func formatSampleRateLabel(_ sr: Int) -> String {
        sr % 1000 == 0 ? "\(sr / 1000) kHz" : String(format: "%.1f kHz", Double(sr) / 1000.0)
    }

    static func wavHeader24BitStereo(sampleRate: Int = 48_000) -> Data {
        let sr = UInt32(max(44_100, sampleRate))
        let byteRate = sr * 6
        var d = Data(capacity: 44)
        func u32(_ v: UInt32) { var le = v.littleEndian; d.append(Data(bytes: &le, count: 4)) }
        func u16(_ v: UInt16) { var le = v.littleEndian; d.append(Data(bytes: &le, count: 2)) }
        let sz: UInt32 = 0x7FFF_F000
        d.append(contentsOf: "RIFF".utf8); u32(sz + 36); d.append(contentsOf: "WAVEfmt ".utf8)
        u32(16); u16(1); u16(2); u32(sr); u32(byteRate); u16(6); u16(24)
        d.append(contentsOf: "data".utf8); u32(sz)
        return d
    }

    var activeClientCount: Int {
        withLock { wavClients.count + pcmClients.count + alacClients.count + flacClients.count }
    }

    /// Real-time HAL-safe client check (never blocks on AudioStreamer.lock!).
    var hasClientsFast: Bool {
        fastState.withLock { $0.clients > 0 }
    }

    var activeStreamingDeviceIDs: [String] {
        withLock {
            var seen = Set<String>()
            var out: [String] = []
            for m in [alacClients, flacClients, pcmClients, wavClients] {
                for c in m.values {
                    if let d = c.deviceID, !d.isEmpty, seen.insert(d).inserted { out.append(d) }
                }
            }
            return out
        }
    }

    var activeCodecLabel: String {
        withLock {
            let srLabel = Self.formatSampleRateLabel(activeSampleRate)
            if !alacClients.isEmpty { return "24-bit ALAC · \(srLabel)" }
            if !flacClients.isEmpty { return "24-bit FLAC · \(srLabel)" }
            if !pcmClients.isEmpty { return "Lossless PCM · 48 kHz" }
            if !wavClients.isEmpty { return "24-bit WAV · \(srLabel)" }
            return ""
        }
    }

    private func notifyClientCount() {
        let count = activeClientCount
        fastState.withLock { $0.clients = count }
        onClientCountChanged?(count)
    }

    func logDebugEvent(_ source: String, _ event: String, extra: [String: Any] = [:]) {
        var row: [String: Any] = ["ts": Int64(Date().timeIntervalSince1970 * 1000), "src": source, "ev": event]
        for (k, v) in extra { row[k] = v }
        withLock {
            debugEvents.append(row)
            if debugEvents.count > 250 { debugEvents.removeFirst(debugEvents.count - 250) }
        }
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
        guard !events.isEmpty else { return }
        let tsNow = Int64(Date().timeIntervalSince1970 * 1000)
        var rows: [[String: Any]] = []
        var lines = Data()
        for e in events.prefix(60) {
            var row = e
            let ev = (row.removeValue(forKey: "ev") as? String) ?? (row.removeValue(forKey: "type") as? String) ?? "client"
            row["ts"] = row["ts"] ?? tsNow
            row["src"] = "client"
            row["ev"] = ev
            rows.append(row)
            if let d = try? JSONSerialization.data(withJSONObject: row) {
                lines.append(d); lines.append(0x0A)
            }
        }
        withLock {
            debugEvents.append(contentsOf: rows)
            if debugEvents.count > 250 { debugEvents.removeFirst(debugEvents.count - 250) }
        }
        guard !lines.isEmpty else { return }
        let url = debugLogURL
        guardQueue.async {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let sz = attrs[.size] as? UInt64, sz > 512_000 {
                try? FileManager.default.removeItem(at: url)
            }
            if let fh = try? FileHandle(forWritingTo: url) {
                _ = try? fh.seekToEnd(); fh.write(lines); try? fh.close()
            } else {
                try? lines.write(to: url, options: .atomic)
            }
        }
    }

    func debugReport() -> [String: Any] {
        let evs = withLock { debugEvents }
        return ["stats": stats(), "logPath": debugLogURL.path, "events": evs]
    }

    func stats() -> [String: Any] {
        withLock {
            let total = wavClients.count + pcmClients.count + alacClients.count + flacClients.count
            return [
                "active": isCapturing,
                "wavClients": wavClients.count,
                "pcmClients": pcmClients.count,
                "alacClients": alacClients.count,
                "flacClients": flacClients.count,
                "losslessClients": alacClients.count + flacClients.count,
                "alacSupported": alacEncoder != nil,
                "flacSupported": flacEncoder != nil,
                "losslessSupported": alacEncoder != nil || flacEncoder != nil,
                "clients": total,
                "packetsSent": packetsSent,
                "alacFragsSent": alacFragsSent,
                "flacFragsSent": flacFragsSent,
                "losslessFragsSent": alacFragsSent + flacFragsSent,
                "packetsDropped": packetsDropped,
                "lastPacketIntervalMs": (lastIntervalMs * 10).rounded() / 10,
                "scGapsOver45ms": scGapsOver45ms,
                "scMaxGapMs": (scMaxGapMs * 10).rounded() / 10,
                "scSampleRate": scSampleRate,
                "activeSampleRate": activeSampleRate,
                "alacAvgEncodeMs": ((alacEncoder?.avgEncodeMs ?? 0) * 100).rounded() / 100,
                "flacAvgEncodeMs": ((flacEncoder?.avgEncodeMs ?? 0) * 100).rounded() / 100,
                "macMuteLocked": preStreamMacVolume != nil,
                "format": "24-bit / \(Self.formatSampleRateLabel(activeSampleRate)) Bit-Exact Lossless ALAC + FLAC fMP4",
                "wavFormat": "\(Self.formatSampleRateLabel(activeSampleRate)) / 24-bit Lossless WAV",
                "lossless": true
            ]
        }
    }

    private static func nativeOutputSampleRate() -> Int {
        let dev = MusicController.shared.defaultOutputDeviceID()
        guard dev != AudioDeviceID(kAudioObjectUnknown) else { return 48_000 }
        var sr: Float64 = 48_000
        var sz = UInt32(MemoryLayout<Float64>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        if AudioObjectGetPropertyData(dev, &addr, 0, nil, &sz, &sr) == noErr {
            let i = Int(sr.rounded())
            if [44_100, 48_000, 88_200, 96_000, 176_400, 192_000].contains(i) { return i }
        }
        return 48_000
    }

    private func ensureEncodersLocked(desiredSR: Int) {
        if alacEncoder == nil || alacEncoder?.sampleRate != desiredSR {
            alacEncoder = LosslessFMP4Encoder(codec: .alac, sampleRate: desiredSR) ?? LosslessFMP4Encoder(codec: .alac, sampleRate: 48_000)
        }
        if flacEncoder == nil || flacEncoder?.sampleRate != desiredSR {
            flacEncoder = LosslessFMP4Encoder(codec: .flac, sampleRate: desiredSR) ?? LosslessFMP4Encoder(codec: .flac, sampleRate: 48_000)
        }
        activeSampleRate = alacEncoder?.sampleRate ?? flacEncoder?.sampleRate ?? 48_000
    }

    func subscribe(demoMode: Bool, deviceID: String? = nil) -> (id: UUID, stream: AsyncStream<Data>) {
        let id = UUID()
        let desiredSR = demoMode ? 48_000 : Self.nativeOutputSampleRate()
        let s = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(64)) { c in
            let (start, sr) = withLock { () -> (Bool, Int) in
                let st = !isCapturing
                if st { ensureEncodersLocked(desiredSR: desiredSR) }
                wavClients[id] = StreamClient(deviceID: deviceID, cont: c)
                return (st, activeSampleRate)
            }
            c.yield(Self.wavHeader24BitStereo(sampleRate: sr))
            c.onTermination = { [weak self] _ in self?.unsubscribe(id) }
            logDebugEvent("server", "sub_lossless_wav", extra: ["demo": demoMode, "sr": sr])
            notifyClientCount()
            if start { Task { await self.startCapture(demoMode: demoMode) } }
        }
        return (id, s)
    }

    func subscribePCM(demoMode: Bool, deviceID: String? = nil) -> (id: UUID, stream: AsyncStream<Data>) {
        let id = UUID()
        let s = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(96)) { c in
            let start = withLock { () -> Bool in
                pcmClients[id] = StreamClient(deviceID: deviceID, cont: c)
                return !isCapturing
            }
            c.onTermination = { [weak self] _ in self?.unsubscribe(id) }
            logDebugEvent("server", "sub_lossless_pcm", extra: ["demo": demoMode, "sr": 48_000])
            notifyClientCount()
            if start { Task { await self.startCapture(demoMode: demoMode) } }
        }
        return (id, s)
    }

    /// Subscribes to 24-bit Stereo Bit-Exact Apple Lossless (ALAC) or FLAC (`fLaC`) in ISO BMFF fMP4 at the Mac's native sample rate.
    func subscribeLossless(codec: LosslessCodec, demoMode: Bool, deviceID: String? = nil) -> (id: UUID, stream: AsyncStream<Data>) {
        let id = UUID()
        let desiredSR = demoMode ? 48_000 : Self.nativeOutputSampleRate()
        let s = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(64)) { c in
            let (start, sr, initBytes) = withLock { () -> (Bool, Int, Int) in
                let st = !isCapturing
                if st { ensureEncodersLocked(desiredSR: desiredSR) }
                if codec == .alac {
                    if alacClients.isEmpty { alacEncoder?.reset() }
                    if let enc = alacEncoder { c.yield(enc.initSegment) }
                    alacClients[id] = StreamClient(deviceID: deviceID, cont: c)
                } else {
                    if flacClients.isEmpty { flacEncoder?.reset() }
                    if let enc = flacEncoder { c.yield(enc.initSegment) }
                    flacClients[id] = StreamClient(deviceID: deviceID, cont: c)
                }
                let enc = (codec == .alac) ? alacEncoder : flacEncoder
                return (st, activeSampleRate, enc?.initSegment.count ?? 0)
            }
            c.onTermination = { [weak self] _ in self?.unsubscribe(id) }
            logDebugEvent("server", "sub_lossless_\(codec.rawValue)", extra: ["demo": demoMode, "sr": sr, "initBytes": initBytes])
            notifyClientCount()
            if start { Task { await self.startCapture(demoMode: demoMode) } }
        }
        return (id, s)
    }

    func unsubscribe(_ id: UUID) {
        let empty = withLock { () -> Bool in
            wavClients.removeValue(forKey: id)
            pcmClients.removeValue(forKey: id)
            alacClients.removeValue(forKey: id)
            flacClients.removeValue(forKey: id)
            return wavClients.isEmpty && pcmClients.isEmpty && alacClients.isEmpty && flacClients.isEmpty
        }
        notifyClientCount()
        if empty { Task { await stopCapture() } }
    }

    private func broadcastALAC(_ frags: [Data]) {
        guard !frags.isEmpty else { return }
        let targets = withLock { () -> [AsyncStream<Data>.Continuation] in
            alacFragsSent += UInt64(frags.count)
            return alacClients.values.map(\.cont)
        }
        for f in frags {
            for c in targets { if case .dropped = c.yield(f) { withLock { packetsDropped += 1 } } }
        }
    }

    private func broadcastFLAC(_ frags: [Data]) {
        guard !frags.isEmpty else { return }
        let targets = withLock { () -> [AsyncStream<Data>.Continuation] in
            flacFragsSent += UInt64(frags.count)
            return flacClients.values.map(\.cont)
        }
        for f in frags {
            for c in targets { if case .dropped = c.yield(f) { withLock { packetsDropped += 1 } } }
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
            let active = self.withLock { self.isCapturing && !self.isDemoCapture }
            guard active else { return }
            if let sv = MusicController.shared.systemVolume(), !sv.muted || sv.volume > 0 {
                self.enforceMacZeroLocked()
                self.logDebugEvent("server", "mute_guard_reasserted", extra: ["attemptedVol": sv.volume, "attemptedMute": sv.muted])
            }
        }
        let routeBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let active = self.withLock { self.isCapturing && !self.isDemoCapture }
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
        let targets = withLock { wavClients.values.map(\.cont) }
        for c in targets { if case .dropped = c.yield(d) { withLock { packetsDropped += 1 } } }
    }

    private func emitPCM16(_ stereo: ArraySlice<Int16>) {
        let (targets, sNum) = withLock { () -> ([AsyncStream<Data>.Continuation], UInt32) in
            let t = pcmClients.values.map(\.cont)
            guard !t.isEmpty else { return ([], 0) }
            let n = seq; seq &+= 1
            let now = CFAbsoluteTimeGetCurrent()
            if lastPacketAt > 0 { lastIntervalMs = (now - lastPacketAt) * 1000 }
            lastPacketAt = now; packetsSent += 1
            return (t, n)
        }
        guard !targets.isEmpty else { return }
        var pkt = Data(count: 8 + stereo.count * 2)
        pkt.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: sNum.littleEndian, toByteOffset: 0, as: UInt32.self)
            raw.storeBytes(of: UInt32(48_000).littleEndian, toByteOffset: 4, as: UInt32.self)
            let base = stereo.startIndex
            for i in 0..<stereo.count {
                raw.storeBytes(of: stereo[base + i].littleEndian, toByteOffset: 8 + i * 2, as: Int16.self)
            }
        }
        for c in targets { if case .dropped = c.yield(pkt) { withLock { packetsDropped += 1 } } }
    }

    private func pushPCM16(_ samples: [Int16]) {
        let chunks = withLock { () -> [[Int16]] in
            guard !pcmClients.isEmpty else { return [] }
            pcmAccum.append(contentsOf: samples)
            let stride = packetFrames * 2
            let fullCount = (pcmAccum.count / stride) * stride
            guard fullCount > 0 else { return [] }
            var out: [[Int16]] = []
            out.reserveCapacity(fullCount / stride)
            var off = 0
            while off < fullCount {
                out.append(Array(pcmAccum[off..<(off + stride)]))
                off += stride
            }
            pcmAccum.removeFirst(fullCount)
            return out
        }
        for ch in chunks { emitPCM16(ch[...]) }
    }

    private var usingCoreAudioTap = false

    /// Receives already-DSP-processed stereo interleaved float32 samples directly from CoreAudioTap's real-time IOProc
    /// into a preallocated SPSC ring buffer (ZERO heap allocations, ZERO AudioStreamer.lock acquisitions on HAL thread!).
    func ingestProcessedFloat32(_ ptr: UnsafePointer<Float>, frameCount: Int, sampleRate: Double) {
        guard frameCount > 0 else { return }
        let sampleCount = frameCount * 2
        let mask = halRingCap - 1
        let ring = halRingBuf
        let wr = halWr.load(ordering: .relaxed)
        let rd = halRd.load(ordering: .acquiring)
        let avail = halRingCap - (wr &- rd)
        let toWrite = min(sampleCount, max(0, avail - 4))
        if toWrite > 0 {
            let start = wr & mask
            let first = min(toWrite, halRingCap - start)
            memcpy(ring.advanced(by: start), ptr, first * MemoryLayout<Float>.size)
            if toWrite > first {
                memcpy(ring, ptr.advanced(by: first), (toWrite - first) * MemoryLayout<Float>.size)
            }
            halWr.store(wr &+ toWrite, ordering: .releasing)
        }
        let shouldSchedule: Bool = fastState.withLock { st in
            st.sr = sampleRate
            if st.drainScheduled { return false }
            st.drainScheduled = true
            return true
        }
        if shouldSchedule {
            queue.async { [weak self] in self?.drainHALRing() }
        }
    }

    private func drainHALRing() {
        let mask = halRingCap - 1
        let ring = halRingBuf
        while true {
            let wr = halWr.load(ordering: .acquiring)
            let rd = halRd.load(ordering: .relaxed)
            let avail = wr &- rd
            if avail < 2 {
                let more: Bool = fastState.withLock { st in
                    if halWr.load(ordering: .acquiring) &- halRd.load(ordering: .relaxed) >= 2 { return true }
                    st.drainScheduled = false
                    return false
                }
                if !more { return }
                continue
            }
            let samples = min(avail & ~1, halDrainScratch.count)
            let start = rd & mask
            let first = min(samples, halRingCap - start)
            halDrainScratch.withUnsafeMutableBufferPointer { dst in
                guard let base = dst.baseAddress else { return }
                memcpy(base, ring.advanced(by: start), first * MemoryLayout<Float>.size)
                if samples > first {
                    memcpy(base.advanced(by: first), ring, (samples - first) * MemoryLayout<Float>.size)
                }
            }
            halRd.store(rd &+ samples, ordering: .releasing)
            let sr = fastState.withLock { $0.sr }
            emitProcessedBlock(halDrainScratch, frameCount: samples >> 1, sampleRate: sr)
        }
    }

    private func emitProcessedBlock(_ interleaved: [Float], frameCount: Int, sampleRate: Double) {
        let nowSC = CFAbsoluteTimeGetCurrent()
        let incomingSR = Int(sampleRate.rounded())
        let (snap, staleConts) = withLock { () -> ((Bool, Bool, Bool, Bool, LosslessFMP4Encoder?, LosslessFMP4Encoder?), [AsyncStream<Data>.Continuation]) in
            lastSCAt = nowSC; lastAudioAt = nowSC; scSampleRate = sampleRate
            var stale: [AsyncStream<Data>.Continuation] = []
            if incomingSR >= 44_100 && incomingSR <= 192_000 && incomingSR != activeSampleRate {
                ensureEncodersLocked(desiredSR: incomingSR)
                stale = Array(alacClients.values.map(\.cont)) + Array(flacClients.values.map(\.cont)) + Array(wavClients.values.map(\.cont))
                alacClients.removeAll(); flacClients.removeAll(); wavClients.removeAll()
            }
            return ((!wavClients.isEmpty, !pcmClients.isEmpty, !alacClients.isEmpty, !flacClients.isEmpty, alacEncoder, flacEncoder), stale)
        }
        if !staleConts.isEmpty {
            logDebugEvent("server", "sr_change_reset", extra: ["newSR": incomingSR, "closed": staleConts.count])
            for c in staleConts { c.finish() }
            notifyClientCount()
        }
        guard snap.0 || snap.1 || snap.2 || snap.3 else { return }

        if snap.0 || snap.2 || snap.3 {
            var d = Data(count: frameCount * 6)
            d.withUnsafeMutableBytes { out in
                guard let dst = out.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let scale24: Float = 8_388_607.0
                for i in 0..<frameCount {
                    let lf = max(-1.0 as Float, min(1.0 as Float, interleaved[i * 2]))
                    let rf = max(-1.0 as Float, min(1.0 as Float, interleaved[i * 2 + 1]))
                    let ul = UInt32(bitPattern: Int32((lf * scale24).rounded()))
                    let ur = UInt32(bitPattern: Int32((rf * scale24).rounded()))
                    let base = i * 6
                    dst[base]     = UInt8(truncatingIfNeeded: ul)
                    dst[base + 1] = UInt8(truncatingIfNeeded: ul >> 8)
                    dst[base + 2] = UInt8(truncatingIfNeeded: ul >> 16)
                    dst[base + 3] = UInt8(truncatingIfNeeded: ur)
                    dst[base + 4] = UInt8(truncatingIfNeeded: ur >> 8)
                    dst[base + 5] = UInt8(truncatingIfNeeded: ur >> 16)
                }
            }
            if snap.0 { broadcastWAV(d) }
            if snap.2, let enc = snap.4 {
                let frags = enc.encode(pcm24: d)
                if !frags.isEmpty { broadcastALAC(frags) }
            }
            if snap.3, let enc = snap.5 {
                let frags = enc.encode(pcm24: d)
                if !frags.isEmpty { broadcastFLAC(frags) }
            }
        }
        if snap.1 {
            let srcRate = sampleRate > 1000 ? sampleRate : 48_000
            let s16: [Int16]
            if abs(srcRate - 48_000) < 10 {
                var arr = [Int16](repeating: 0, count: frameCount * 2)
                for i in 0..<(frameCount * 2) {
                    arr[i] = Int16((Double(max(-1, min(1, interleaved[i]))) * 32_767).rounded())
                }
                s16 = arr
            } else {
                let ratio = srcRate / 48_000
                let outFrames = max(1, Int((Double(frameCount) / ratio).rounded()))
                var arr = [Int16](repeating: 0, count: outFrames * 2)
                for i in 0..<outFrames {
                    let pos = Double(i) * ratio
                    let i0 = min(frameCount - 1, Int(pos)), i1 = min(frameCount - 1, i0 + 1)
                    let frac = Float(pos - Double(i0))
                    let l = interleaved[i0 * 2] + (interleaved[i1 * 2] - interleaved[i0 * 2]) * frac
                    let r = interleaved[i0 * 2 + 1] + (interleaved[i1 * 2 + 1] - interleaved[i0 * 2 + 1]) * frac
                    arr[i * 2] = Int16((Double(max(-1, min(1, l))) * 32_767).rounded())
                    arr[i * 2 + 1] = Int16((Double(max(-1, min(1, r))) * 32_767).rounded())
                }
                s16 = arr
            }
            pushPCM16(s16)
        }
    }

    private func startCapture(demoMode: Bool) async {
        let tapLive = !demoMode && CoreAudioTap.shared.isLive
        let (already, shouldLockMac, sampleRate) = withLock { () -> (Bool, Bool, Int) in
            if isCapturing { return (true, false, activeSampleRate) }
            isCapturing = true; isDemoCapture = demoMode; usingCoreAudioTap = tapLive
            lastAudioAt = CFAbsoluteTimeGetCurrent(); lastSCAt = 0; scGapsOver45ms = 0; scMaxGapMs = 0
            pcmAccum.removeAll(keepingCapacity: true)
            alacEncoder?.reset(); flacEncoder?.reset()
            return (false, !demoMode && !tapLive && preStreamMacVolume == nil, activeSampleRate)
        }
        if already { return }
        if tapLive {
            // CoreAudioTap already mutes Music.app cleanly via .mutedWhenTapped and feeds ingestProcessedFloat32!
            startTimers(demo: false)
            logDebugEvent("server", "stream_via_coreaudio_tap", extra: ["sr": sampleRate])
            return
        }
        if shouldLockMac {
            let snap = await Task.detached(priority: .userInitiated) { () -> (Int, Bool) in
                let prev = MusicController.shared.systemVolume() ?? (50, false)
                _ = MusicController.shared.setSystemMute(true)
                _ = MusicController.shared.setSystemVolume(0)
                return prev
            }.value
            withLock {
                if isCapturing && preStreamMacVolume == nil {
                    preStreamMacVolume = snap.0
                    preStreamMacMuted = snap.1
                }
            }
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
            cfg.sampleRate = sampleRate; cfg.channelCount = 2; cfg.width = 2; cfg.height = 2
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            let sc = SCStream(filter: filter, configuration: cfg, delegate: self)
            try sc.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
            let stillWantedBefore = withLock { isCapturing && (!wavClients.isEmpty || !pcmClients.isEmpty || !alacClients.isEmpty || !flacClients.isEmpty) }
            guard stillWantedBefore else { return }
            try await sc.startCapture()
            let attached: Bool = withLock {
                guard isCapturing && (!wavClients.isEmpty || !pcmClients.isEmpty || !alacClients.isEmpty || !flacClients.isEmpty) else { return false }
                stream = sc
                return true
            }
            if !attached { try? await sc.stopCapture() }
        } catch {
            NSLog("[Sonoris] AudioStreamer start failed: \(error)")
            await stopCapture(force: true)
        }
    }

    private func startTimers(demo: Bool) {
        let sr = withLock { activeSampleRate }
        let frames20ms = max(480, Int((Double(sr) * 0.020).rounded()))
        let silence16 = [Int16](repeating: 0, count: packetFrames * 2)
        let silence24 = Data(count: frames20ms * 6)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(demo ? 0 : 120), repeating: .milliseconds(20), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let snap = self.withLock { () -> (Bool, Bool, Bool, Bool, Bool, LosslessFMP4Encoder?, LosslessFMP4Encoder?) in
                let idle = CFAbsoluteTimeGetCurrent() - self.lastAudioAt
                // Never inject out-of-phase silence while CoreAudioTap or ScreenCaptureKit is actively delivering frames!
                if !demo && idle <= 0.60 { return (false, false, false, false, false, nil, nil) }
                if !demo { self.pcmAccum.removeAll(keepingCapacity: true) }
                return (self.isCapturing, !self.alacClients.isEmpty, !self.flacClients.isEmpty, !self.pcmClients.isEmpty, !self.wavClients.isEmpty, self.alacEncoder, self.flacEncoder)
            }
            guard snap.0 else { return }
            if snap.1, let enc = snap.5 {
                let frags = enc.encode(pcm24: silence24)
                if !frags.isEmpty { self.broadcastALAC(frags) }
            }
            if snap.2, let enc = snap.6 {
                let frags = enc.encode(pcm24: silence24)
                if !frags.isEmpty { self.broadcastFLAC(frags) }
            }
            if snap.3 { self.emitPCM16(silence16[...]) }
            if snap.4 { self.broadcastWAV(silence24) }
        }
        withLock {
            keepaliveTimer?.cancel(); demoTimer?.cancel()
            if demo { demoTimer = t } else { keepaliveTimer = t }
        }
        t.resume()
    }

    func stopCapture(force: Bool = false) async {
        let state = withLock { () -> (Bool, SCStream?, DispatchSourceTimer?, DispatchSourceTimer?, Int?, Bool?, [AsyncStream<Data>.Continuation]) in
            if !force && (!wavClients.isEmpty || !pcmClients.isEmpty || !alacClients.isEmpty || !flacClients.isEmpty) {
                return (false, nil, nil, nil, nil, nil, [])
            }
            let sc = stream; stream = nil
            let dt = demoTimer; demoTimer = nil
            let kt = keepaliveTimer; keepaliveTimer = nil
            let restoreVol = preStreamMacVolume; preStreamMacVolume = nil
            let restoreMute = preStreamMacMuted; preStreamMacMuted = nil
            isCapturing = false; pcmAccum.removeAll(keepingCapacity: false)
            var toClose: [AsyncStream<Data>.Continuation] = []
            if force {
                toClose = Array(wavClients.values.map(\.cont)) + Array(pcmClients.values.map(\.cont))
                    + Array(alacClients.values.map(\.cont)) + Array(flacClients.values.map(\.cont))
                wavClients.removeAll(); pcmClients.removeAll(); alacClients.removeAll(); flacClients.removeAll()
            }
            return (true, sc, dt, kt, restoreVol, restoreMute, toClose)
        }
        guard state.0 else { return }
        if !state.6.isEmpty {
            for c in state.6 { c.finish() }
            notifyClientCount()
        }
        state.2?.cancel(); state.3?.cancel()
        guardQueue.sync { self.removeMacMuteGuard() }
        if let sc = state.1 { try? await sc.stopCapture() }
        if let vol = state.4 {
            let wasMuted = state.5 ?? false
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
        let snap = withLock { () -> (Bool, Double, Bool, Bool, Bool, Bool, LosslessFMP4Encoder?, LosslessFMP4Encoder?) in
            var logGap = false, gapVal = 0.0
            if lastSCAt > 0 {
                let gapMs = (nowSC - lastSCAt) * 1000
                if gapMs > scMaxGapMs { scMaxGapMs = gapMs }
                if gapMs > 45 { scGapsOver45ms += 1 }
                if gapMs > 65 { logGap = true; gapVal = (gapMs * 10).rounded() / 10 }
            }
            lastSCAt = nowSC; lastAudioAt = nowSC; scSampleRate = asbd.mSampleRate
            return (logGap, gapVal, !wavClients.isEmpty, !pcmClients.isEmpty, !alacClients.isEmpty, !flacClients.isEmpty, alacEncoder, flacEncoder)
        }
        if snap.0 { logDebugEvent("server", "sc_gap", extra: ["gapMs": snap.1, "frames": frames, "sr": asbd.mSampleRate]) }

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

        // Run ScreenCaptureKit stereo frames through AudioDSPEngine so Parametric EQ & DJ FX work identically on fallback path!
        var interleaved = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            let (lf, rf) = samplePair(i)
            interleaved[i * 2] = lf
            interleaved[i * 2 + 1] = rf
        }
        interleaved.withUnsafeMutableBufferPointer { buf in
            if let base = buf.baseAddress {
                AudioDSPEngine.shared.processInterleaved(base, frameCount: frames, sampleRate: asbd.mSampleRate)
            }
        }
        emitProcessedBlock(interleaved, frameCount: frames, sampleRate: asbd.mSampleRate)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        NSLog("[Sonoris] AudioStreamer stopped with error: \(error)")
        Task { await stopCapture(force: true) }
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
