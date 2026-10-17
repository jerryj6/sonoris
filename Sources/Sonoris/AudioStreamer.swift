import Foundation
import CoreGraphics
import CoreMedia
import ScreenCaptureKit
import FlyingSocks

/// Streams live 48 kHz / 24-bit stereo uncompressed LPCM (WAV) from Music.app via ScreenCaptureKit.
final class AudioStreamer: NSObject, @unchecked Sendable, SCStreamOutput, SCStreamDelegate {
    static let shared = AudioStreamer()

    private let lock = NSLock()
    private var clients: [UUID: AsyncStream<Data>.Continuation] = [:]
    private var stream: SCStream?
    private let sampleQueue = DispatchQueue(label: "sonoris.audio.capture", qos: .userInteractive)
    private var isCapturing = false
    private var demoTimer: DispatchSourceTimer?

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
        return clients.count
    }

    func subscribe(demoMode: Bool) -> (id: UUID, stream: AsyncStream<Data>) {
        let id = UUID()
        let asyncStream = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(96)) { cont in
            cont.yield(Self.wavHeader48k24BitStereo())
            self.lock.lock()
            self.clients[id] = cont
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
        clients.removeValue(forKey: id)
        let empty = clients.isEmpty
        lock.unlock()
        if empty {
            Task { await stopCapture() }
        }
    }

    private func broadcast(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        let targets = Array(clients.values)
        lock.unlock()
        for c in targets {
            c.yield(chunk)
        }
    }

    private func startCapture(demoMode: Bool) async {
        lock.lock()
        if isCapturing {
            lock.unlock()
            return
        }
        isCapturing = true
        lock.unlock()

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
            guard let display = content.displays.first else {
                await stopCapture()
                return
            }
            let musicApps = content.applications.filter { $0.bundleIdentifier == "com.apple.Music" }
            let filter: SCContentFilter
            if !musicApps.isEmpty {
                filter = SCContentFilter(display: display, including: musicApps, exceptingWindows: [])
            } else {
                filter = SCContentFilter(display: display, excludingWindows: [])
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
            NSLog("[Sonoris] AudioStreamer started (48 kHz / 24-bit LPCM)")
        } catch {
            NSLog("[Sonoris] AudioStreamer start failed: \(error)")
            await stopCapture()
        }
    }

    private func startDemoSilence() {
        let timer = DispatchSource.makeTimerSource(queue: sampleQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(50))
        // 50 ms of 48 kHz / 24-bit stereo silence = 48000 * 0.05 * 6 = 14400 bytes
        let silence = Data(count: 14_400)
        timer.setEventHandler { [weak self] in
            self?.broadcast(silence)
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
        isCapturing = false
        lock.unlock()

        dt?.cancel()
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

        // Pack into 24-bit signed little-endian interleaved stereo PCM (6 bytes/frame)
        var pcm = Data(count: frames * 6)
        pcm.withUnsafeMutableBytes { dstRaw in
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
        broadcast(pcm)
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
