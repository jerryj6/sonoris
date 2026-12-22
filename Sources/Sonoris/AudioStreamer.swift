import Foundation
import CoreGraphics
import CoreMedia
import ScreenCaptureKit
import FlyingSocks

/// Streams live Music.app audio via ScreenCaptureKit to both:
/// - `/stream`: 48 kHz / 24-bit stereo uncompressed LPCM (WAV, 2304 kbps)
/// - `/ws-audio`: low-latency binary WebSocket packets (4-byte LE seq + 20ms 48 kHz / 16-bit stereo PCM, 1536 kbps)
/// with a silence-keepalive watchdog so iOS Safari's background audio session never stalls.
final class AudioStreamer: NSObject, @unchecked Sendable, SCStreamOutput, SCStreamDelegate {
    static let shared = AudioStreamer()

    private let lock = NSLock()
    private var wavClients: [UUID: AsyncStream<Data>.Continuation] = [:]
    private var pcm16Clients: [UUID: AsyncStream<Data>.Continuation] = [:]
    private var stream: SCStream?
    private let sampleQueue = DispatchQueue(label: "sonoris.audio.capture", qos: .userInteractive)
    private var isCapturing = false
    private var demoTimer: DispatchSourceTimer?
    private var keepaliveTimer: DispatchSourceTimer?

    // 20ms packet accumulator for 48 kHz / 16-bit stereo (960 frames * 4 bytes = 3840 bytes)
    private let pcm16PacketBytes = 3_840
    private var pcm16Accum = Data()
    private var seq: UInt32 = 0
    private var lastAudioAt = CFAbsoluteTimeGetCurrent()
    private var packetsSent: UInt64 = 0
    private var packetsDropped: UInt64 = 0
    private var lastPacketAt: CFAbsoluteTime = 0
    private var lastPacketIntervalMs: Double = 0

    static func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    static func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    static func wavHeader48k24BitStereo() -> Data {
        var d = Data(capacity: 44)
        func appendLE32(_ v: UInt32) {
            var le = v.littleEndian
            d.append(Data(bytes: &le, count: 4))
        }
        func appendLE16(_ v: UInt16) {
            var le = v.littleEndian
            d.append(Data(bytes: &le, count: 2))
        }
        let dataSize: UInt32 = 0x7FFF_F000
        d.append(contentsOf: "RIFF".utf8)
        appendLE32(dataSize + 36)
        d.append(contentsOf: "WAVE".utf8)
        d.append(contentsOf: "fmt ".utf8)
        appendLE32(16)        // PCM fmt chunk size
        appendLE16(1)         // AudioFormat = 1 (LPCM)
        appendLE16(2)         // NumChannels = 2 (Stereo)
        appendLE32(48_000)    // SampleRate = 48000 Hz
        appendLE32(288_000)   // ByteRate = 48000 * 2 * 3
        appendLE16(6)         // BlockAlign = 2 * 3
        appendLE16(24)        // BitsPerSample = 24
        d.append(contentsOf: "data".utf8)
        appendLE32(dataSize)
        return d
    }

    var activeClientCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return wavClients.count + pcm16Clients.count
    }

    func stats() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return [
            "active": isCapturing,
            "wavClients": wavClients.count,
            "wsClients": pcm16Clients.count,
            "clients": wavClients.count + pcm16Clients.count,
            "packetsSent": packetsSent,
            "packetsDropped": packetsDropped,
            "lastPacketIntervalMs": (lastPacketIntervalMs * 10).rounded() / 10,
            "format": "48 kHz / 16-bit Binary WS PCM (1536 kbps)",
            "wavFormat": "48 kHz / 24-bit Lossless WAV (2304 kbps)",
            "bitrateKbps": 1536
        ]
    }

    func subscribe(demoMode: Bool) -> (id: UUID, stream: AsyncStream<Data>) {
        let id = UUID()
        let asyncStream = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(96)) { cont in
            cont.yield(Self.wavHeader48k24BitStereo())
            self.lock.lock()
            self.wavClients[id] = cont
            let shouldStart = !self.isCapturing
            self.lock.unlock()

            cont.onTermination = { [weak self] _ in
                self?.unsubscribe(id)
            }

            if shouldStart {
                Task { await self.startCapture(demoMode: demoMode) }
            }
        }
        return (id, asyncStream)
    }

    func subscribePCM16(demoMode: Bool) -> (id: UUID, stream: AsyncStream<Data>) {
        let id = UUID()
        let asyncStream = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(32)) { cont in
            self.lock.lock()
            self.pcm16Clients[id] = cont
            let shouldStart = !self.isCapturing
            self.lock.unlock()

            cont.onTermination = { [weak self] _ in
                self?.unsubscribe(id)
            }

            if shouldStart {
                Task { await self.startCapture(demoMode: demoMode) }
            }
        }
        return (id, asyncStream)
    }

    func unsubscribe(_ id: UUID) {
        lock.lock()
        wavClients.removeValue(forKey: id)
        pcm16Clients.removeValue(forKey: id)
        let empty = wavClients.isEmpty && pcm16Clients.isEmpty
        lock.unlock()
        if empty {
            Task { await stopCapture() }
        }
    }

    private func broadcastWAV(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        let targets = Array(wavClients.values)
        lock.unlock()
        for c in targets {
            let res = c.yield(chunk)
            if case .dropped = res {
                lock.lock(); packetsDropped += 1; lock.unlock()
            }
        }
    }

    private func emitPCM16Packet(_ payload: Data) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let currentSeq = seq
        seq &+= 1
        if lastPacketAt > 0 {
            lastPacketIntervalMs = (now - lastPacketAt) * 1000.0
        }
        lastPacketAt = now
        packetsSent += 1
        let targets = Array(pcm16Clients.values)
        lock.unlock()
        guard !targets.isEmpty else { return }

        var packet = Data(capacity: 4 + payload.count)
        var leSeq = currentSeq.littleEndian
        packet.append(Data(bytes: &leSeq, count: 4))
        packet.append(payload)

        for c in targets {
            let res = c.yield(packet)
            if case .dropped = res {
                lock.lock(); packetsDropped += 1; lock.unlock()
            }
        }
    }

    private func appendPCM16(_ bytes: Data) {
        lock.lock()
        pcm16Accum.append(bytes)
        var ready: [Data] = []
        while pcm16Accum.count >= pcm16PacketBytes {
            ready.append(pcm16Accum.prefix(pcm16PacketBytes))
            pcm16Accum.removeFirst(pcm16PacketBytes)
        }
        lock.unlock()
        for pkt in ready {
            emitPCM16Packet(pkt)
        }
    }

    private func startCapture(demoMode: Bool) async {
        lock.lock()
        if isCapturing {
            lock.unlock()
            return
        }
        isCapturing = true
        lastAudioAt = CFAbsoluteTimeGetCurrent()
        pcm16Accum.removeAll(keepingCapacity: true)
        lock.unlock()

        startKeepaliveWatchdog()

        if demoMode {
            startDemoSilence()
            return
        }

        guard Self.hasPermission() else {
            _ = Self.requestPermission()
            await stopCapture()
            return
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let musicApps = content.applications.filter { $0.bundleIdentifier == "com.apple.Music" }
            let filter: SCContentFilter
            if let display = content.displays.first {
                if !musicApps.isEmpty {
                    filter = SCContentFilter(display: display, including: musicApps, exceptingWindows: [])
                } else {
                    filter = SCContentFilter(display: display, excludingWindows: [])
                }
            } else if let musicWin = content.windows.first(where: { $0.owningApplication?.bundleIdentifier == "com.apple.Music" }) ?? content.windows.first {
                filter = SCContentFilter(desktopIndependentWindow: musicWin)
                NSLog("[Sonoris] AudioStreamer using window fallback (no active display)")
            } else {
                NSLog("[Sonoris] AudioStreamer: no display or window available")
                await stopCapture()
                return
            }

            let cfg = SCStreamConfiguration()
            cfg.capturesAudio = true
            cfg.excludesCurrentProcessAudio = true
            cfg.sampleRate = 48_000
            cfg.channelCount = 2
            cfg.width = 2
            cfg.height = 2
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)

            let scStream = SCStream(filter: filter, configuration: cfg, delegate: self)
            try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
            try await scStream.startCapture()
            lock.lock()
            self.stream = scStream
            lock.unlock()
            NSLog("[Sonoris] AudioStreamer started (48 kHz dual-mode: 16-bit WS PCM + 24-bit WAV)")
        } catch {
            NSLog("[Sonoris] AudioStreamer start failed: \(error)")
            await stopCapture()
        }
    }

    private func startKeepaliveWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: sampleQueue)
        timer.schedule(deadline: .now() + .milliseconds(80), repeating: .milliseconds(50))
        let silence16 = Data(count: pcm16PacketBytes)
        let silence24 = Data(count: 960 * 6)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let capturing = self.isCapturing
            let idle = CFAbsoluteTimeGetCurrent() - self.lastAudioAt
            let hasWS = !self.pcm16Clients.isEmpty
            let hasWAV = !self.wavClients.isEmpty
            self.lock.unlock()
            guard capturing, idle > 0.08 else { return }
            if hasWS {
                self.emitPCM16Packet(silence16)
            }
            if hasWAV {
                self.broadcastWAV(silence24)
            }
        }
        lock.lock()
        keepaliveTimer?.cancel()
        keepaliveTimer = timer
        lock.unlock()
        timer.resume()
    }

    private func startDemoSilence() {
        let timer = DispatchSource.makeTimerSource(queue: sampleQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        // 20 ms of 48 kHz stereo silence
        let silence24 = Data(count: 960 * 6)
        let silence16 = Data(count: pcm16PacketBytes)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.lastAudioAt = CFAbsoluteTimeGetCurrent()
            let hasWAV = !self.wavClients.isEmpty
            let hasWS = !self.pcm16Clients.isEmpty
            self.lock.unlock()
            if hasWAV { self.broadcastWAV(silence24) }
            if hasWS { self.emitPCM16Packet(silence16) }
        }
        lock.lock()
        demoTimer = timer
        lock.unlock()
        timer.resume()
    }

    func stopCapture() async {
        lock.lock()
        let sc = stream
        stream = nil
        let dt = demoTimer
        demoTimer = nil
        let kt = keepaliveTimer
        keepaliveTimer = nil
        isCapturing = false
        pcm16Accum.removeAll(keepingCapacity: false)
        lock.unlock()

        dt?.cancel()
        kt?.cancel()
        if let sc {
            try? await sc.stopCapture()
            NSLog("[Sonoris] AudioStreamer stopped")
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else { return }
        let asbd = asbdPtr.pointee
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0 else { return }

        var blockBuffer: CMBlockBuffer?
        var ablSizeNeeded = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &ablSizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard ablSizeNeeded > 0 else { return }

        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: ablSizeNeeded,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPtr.deallocate() }
        let ablPtr = rawPtr.assumingMemoryBound(to: AudioBufferList.self)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: ablSizeNeeded,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        guard isFloat, !buffers.isEmpty else { return }

        lock.lock()
        lastAudioAt = CFAbsoluteTimeGetCurrent()
        let needWAV = !wavClients.isEmpty
        let needWS = !pcm16Clients.isEmpty
        lock.unlock()

        if needWAV {
            var pcm24 = Data(count: frames * 6)
            pcm24.withUnsafeMutableBytes { dstRaw in
                guard let dst = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                if isNonInterleaved && buffers.count >= 2,
                   let lPtr = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                   let rPtr = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
                    for i in 0..<frames {
                        Self.writeS24LE(lPtr[i], to: dst + i * 6)
                        Self.writeS24LE(rPtr[i], to: dst + i * 6 + 3)
                    }
                } else if let src = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
                    let ch = Int(max(1, asbd.mChannelsPerFrame))
                    for i in 0..<frames {
                        let l = src[i * ch]
                        let r = ch > 1 ? src[i * ch + 1] : l
                        Self.writeS24LE(l, to: dst + i * 6)
                        Self.writeS24LE(r, to: dst + i * 6 + 3)
                    }
                }
            }
            broadcastWAV(pcm24)
        }

        if needWS {
            var pcm16 = Data(count: frames * 4)
            pcm16.withUnsafeMutableBytes { dstRaw in
                guard let dst = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                if isNonInterleaved && buffers.count >= 2,
                   let lPtr = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                   let rPtr = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
                    for i in 0..<frames {
                        Self.writeS16LE(lPtr[i], to: dst + i * 4)
                        Self.writeS16LE(rPtr[i], to: dst + i * 4 + 2)
                    }
                } else if let src = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
                    let ch = Int(max(1, asbd.mChannelsPerFrame))
                    for i in 0..<frames {
                        let l = src[i * ch]
                        let r = ch > 1 ? src[i * ch + 1] : l
                        Self.writeS16LE(l, to: dst + i * 4)
                        Self.writeS16LE(r, to: dst + i * 4 + 2)
                    }
                }
            }
            appendPCM16(pcm16)
        }
    }

    @inline(__always)
    private static func writeS24LE(_ sample: Float, to dst: UnsafeMutablePointer<UInt8>) {
        let clamped = max(-1.0, min(1.0, sample))
        let val = Int32((Double(clamped) * 8_388_607.0).rounded())
        let u = UInt32(bitPattern: val)
        dst[0] = UInt8(truncatingIfNeeded: u)
        dst[1] = UInt8(truncatingIfNeeded: u >> 8)
        dst[2] = UInt8(truncatingIfNeeded: u >> 16)
    }

    @inline(__always)
    private static func writeS16LE(_ sample: Float, to dst: UnsafeMutablePointer<UInt8>) {
        let clamped = max(-1.0, min(1.0, sample))
        let val = Int16((Double(clamped) * 32_767.0).rounded())
        let u = UInt16(bitPattern: val)
        dst[0] = UInt8(truncatingIfNeeded: u)
        dst[1] = UInt8(truncatingIfNeeded: u >> 8)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("[Sonoris] AudioStreamer stopped with error: \(error)")
        Task { await stopCapture() }
    }
}

/// Bridges an AsyncStream<Data> to FlyingFox's AsyncBufferedSequence<UInt8>.
struct AudioChunkByteSequence: AsyncBufferedSequence, Sendable {
    typealias Element = UInt8
    private let stream: AsyncStream<Data>

    init(stream: AsyncStream<Data>) {
        self.stream = stream
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(iterator: stream.makeAsyncIterator())
    }

    struct AsyncIterator: AsyncBufferedIteratorProtocol {
        typealias Buffer = Data
        var iterator: AsyncStream<Data>.AsyncIterator

        mutating func nextBuffer(suggested count: Int) async throws -> Data? {
            await iterator.next()
        }

        mutating func next() async throws -> UInt8? {
            nil
        }
    }
}
