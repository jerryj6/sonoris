import Foundation
import AudioToolbox

enum LosslessCodec: String, Sendable {
    case alac
    case flac
}

/// 100% bit-exact 24-bit Stereo Lossless ALAC / FLAC encoder (Apple AudioToolbox) + ISO BMFF Fragmented MP4 muxer.
/// Zero lossy compression: captures at the Mac's native hardware sample rate (44.1 / 48 / 88.2 / 96 / 176.4 / 192 kHz)
/// and delivers hardware-decoded lossless audio to iOS Safari ManagedMediaSource (ALAC / fLaC) & Chrome MediaSource (fLaC).
final class LosslessFMP4Encoder: @unchecked Sendable {
    private let lock = NSLock()
    private var converter: AudioConverterRef?
    let codec: LosslessCodec
    let sampleRate: Int
    private let channels: UInt32 = 2
    private var framesPerPacket: Int
    private var pcmRing = Data()
    private var pcmReadOff = 0
    private var seqNum: UInt32 = 1
    private var samplesSent: UInt64 = 0
    private(set) var initSegment = Data()
    private var _avgEncodeMs: Double = 0
    var avgEncodeMs: Double { lock.lock(); defer { lock.unlock() }; return _avgEncodeMs }
    private var encodeCount: UInt64 = 0
    private var maxPacketSize: UInt32 = 65536

    init?(codec: LosslessCodec = .flac, sampleRate: Int = 48_000) {
        let sr = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000].contains(sampleRate) ? sampleRate : 48_000
        self.codec = codec
        self.sampleRate = sr
        self.framesPerPacket = codec == .alac ? 4096 : 4608

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: Float64(sr),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 6,
            mFramesPerPacket: 1,
            mBytesPerFrame: 6,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 24,
            mReserved: 0
        )
        var outDesc = AudioStreamBasicDescription()
        outDesc.mSampleRate = Float64(sr)
        outDesc.mChannelsPerFrame = 2
        switch codec {
        case .alac:
            outDesc.mFormatID = kAudioFormatAppleLossless
            outDesc.mFormatFlags = kAppleLosslessFormatFlag_24BitSourceData
            outDesc.mFramesPerPacket = 4096
        case .flac:
            outDesc.mFormatID = kAudioFormatFLAC
        }

        var conv: AudioConverterRef?
        guard AudioConverterNew(&inDesc, &outDesc, &conv) == noErr, let conv else { return nil }
        self.converter = conv

        var sz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        _ = AudioConverterGetProperty(conv, kAudioConverterCurrentOutputStreamDescription, &sz, &outDesc)
        if outDesc.mFramesPerPacket > 0 { self.framesPerPacket = Int(outDesc.mFramesPerPacket) }

        var maxSz: UInt32 = 65536
        var mSz = UInt32(MemoryLayout<UInt32>.size)
        if AudioConverterGetProperty(conv, kAudioConverterPropertyMaximumOutputPacketSize, &mSz, &maxSz) == noErr, maxSz > 0 {
            self.maxPacketSize = max(maxSz, 65536)
        }

        var cookieSz: UInt32 = 0
        let minCookie: UInt32 = codec == .alac ? 24 : 42
        guard AudioConverterGetPropertyInfo(conv, kAudioConverterCompressionMagicCookie, &cookieSz, nil) == noErr, cookieSz >= minCookie else {
            AudioConverterDispose(conv); self.converter = nil; return nil
        }
        var cookie = Data(count: Int(cookieSz))
        guard cookie.withUnsafeMutableBytes({ AudioConverterGetProperty(conv, kAudioConverterCompressionMagicCookie, &cookieSz, $0.baseAddress!) }) == noErr else {
            AudioConverterDispose(conv); self.converter = nil; return nil
        }
        self.initSegment = Self.buildInitSegment(codec: codec, sampleRate: UInt32(sr), channels: channels, cookie: cookie)
    }

    deinit {
        if let c = converter { AudioConverterDispose(c) }
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        pcmRing.removeAll(keepingCapacity: true)
        pcmReadOff = 0
        seqNum = 1
        samplesSent = 0
        if let c = converter { AudioConverterReset(c) }
    }

    /// Appends 24-bit signed little-endian interleaved stereo PCM (6 bytes/frame) and emits lossless ALAC/FLAC fMP4 fragments.
    func encode(pcm24: Data) -> [Data] {
        lock.lock(); defer { lock.unlock() }
        guard let conv = converter, !pcm24.isEmpty else { return [] }
        pcmRing.append(pcm24)
        let bytesPerFrame = 6
        let packetBytes = framesPerPacket * bytesPerFrame
        var frags: [Data] = []
        while pcmRing.count - pcmReadOff >= packetBytes {
            let chunk = pcmRing.subdata(in: pcmReadOff..<(pcmReadOff + packetBytes))
            pcmReadOff += packetBytes
            let t0 = CFAbsoluteTimeGetCurrent()
            if let pkt = encodeOnePacket(conv: conv, pcm24Chunk: chunk) {
                let dt = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                encodeCount &+= 1
                _avgEncodeMs = encodeCount == 1 ? dt : (_avgEncodeMs * 0.9 + dt * 0.1)
                let frag = Self.buildMediaFragment(seqNum: seqNum, baseDecodeTime: samplesSent, sampleDuration: UInt32(framesPerPacket), packet: pkt)
                seqNum &+= 1
                samplesSent &+= UInt64(framesPerPacket)
                frags.append(frag)
            }
        }
        if pcmReadOff >= 65_536 || pcmReadOff == pcmRing.count {
            if pcmReadOff == pcmRing.count {
                pcmRing.removeAll(keepingCapacity: true)
            } else {
                pcmRing.removeSubrange(0..<pcmReadOff)
            }
            pcmReadOff = 0
        }
        return frags
    }

    private final class FeedBox {
        let data: Data
        var consumed = false
        init(_ data: Data) { self.data = data }
    }

    private var scratchOutBuf = Data()

    private func encodeOnePacket(conv: AudioConverterRef, pcm24Chunk: Data) -> Data? {
        let box = FeedBox(pcm24Chunk)
        let outCap = Int(maxPacketSize)
        if scratchOutBuf.count < outCap { scratchOutBuf = Data(count: outCap) }
        var packetCount: UInt32 = 1
        var outDesc = AudioStreamPacketDescription()

        let needMoreErr: OSStatus = 1836019570 // 'more' — signals streaming boundary without triggering converter EOF
        let status: OSStatus = scratchOutBuf.withUnsafeMutableBytes { outRaw in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: channels, mDataByteSize: UInt32(outCap), mData: outRaw.baseAddress)
            )
            let userPtr = Unmanaged.passUnretained(box).toOpaque()
            return AudioConverterFillComplexBuffer(conv, { _, ioNumberDataPackets, ioData, _, inUserData in
                let feed = Unmanaged<FeedBox>.fromOpaque(inUserData!).takeUnretainedValue()
                if feed.consumed {
                    ioNumberDataPackets.pointee = 0
                    return 1836019570
                }
                feed.consumed = true
                let frames = UInt32(feed.data.count / 6)
                ioNumberDataPackets.pointee = frames
                feed.data.withUnsafeBytes { raw in
                    ioData.pointee.mNumberBuffers = 1
                    ioData.pointee.mBuffers.mNumberChannels = 2
                    ioData.pointee.mBuffers.mDataByteSize = UInt32(feed.data.count)
                    ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: raw.baseAddress)
                }
                return noErr
            }, userPtr, &packetCount, &abl, &outDesc)
        }
        guard (status == noErr || status == needMoreErr), packetCount == 1, outDesc.mDataByteSize > 0 else { return nil }
        let start = Int(outDesc.mStartOffset)
        let len = Int(outDesc.mDataByteSize)
        guard start >= 0, start + len <= scratchOutBuf.count else { return nil }
        return scratchOutBuf.subdata(in: start..<(start + len))
    }

    // MARK: - ISO BMFF fMP4 Muxer (alac + ALACSpecificConfig / fLaC + dfLa)

    private static func be16(_ v: UInt16) -> Data { var x = v.bigEndian; return Data(bytes: &x, count: 2) }
    private static func be32(_ v: UInt32) -> Data { var x = v.bigEndian; return Data(bytes: &x, count: 4) }
    private static func be64(_ v: UInt64) -> Data { var x = v.bigEndian; return Data(bytes: &x, count: 8) }
    private static func box(_ type: String, _ payload: Data) -> Data {
        var d = Data(capacity: 8 + payload.count)
        d.append(be32(UInt32(8 + payload.count)))
        d.append(contentsOf: type.utf8)
        d.append(payload)
        return d
    }
    private static func fullBox(_ type: String, version: UInt8 = 0, flags: UInt32 = 0, _ payload: Data) -> Data {
        var p = Data(capacity: 4 + payload.count)
        p.append(be32((UInt32(version) << 24) | (flags & 0x00FF_FFFF)))
        p.append(payload)
        return box(type, p)
    }

    private static func buildInitSegment(codec: LosslessCodec, sampleRate: UInt32, channels: UInt32, cookie: Data) -> Data {
        var ftypP = Data()
        ftypP.append(contentsOf: "isom".utf8)
        ftypP.append(be32(512))
        ftypP.append(contentsOf: "isomiso5iso6mp41".utf8)
        let ftyp = box("ftyp", ftypP)

        var mvhdP = Data()
        mvhdP.append(be32(0)); mvhdP.append(be32(0)); mvhdP.append(be32(sampleRate)); mvhdP.append(be32(0))
        mvhdP.append(be32(0x0001_0000)); mvhdP.append(be16(0x0100)); mvhdP.append(Data(count: 10))
        for v: UInt32 in [0x0001_0000,0,0, 0,0x0001_0000,0, 0,0,0x4000_0000] { mvhdP.append(be32(v)) }
        mvhdP.append(Data(count: 24)); mvhdP.append(be32(2))
        let mvhd = fullBox("mvhd", mvhdP)

        var tkhdP = Data()
        tkhdP.append(be32(0)); tkhdP.append(be32(0)); tkhdP.append(be32(1)); tkhdP.append(be32(0)); tkhdP.append(be32(0))
        tkhdP.append(Data(count: 8)); tkhdP.append(be16(0)); tkhdP.append(be16(0)); tkhdP.append(be16(0x0100)); tkhdP.append(be16(0))
        for v: UInt32 in [0x0001_0000,0,0, 0,0x0001_0000,0, 0,0,0x4000_0000] { tkhdP.append(be32(v)) }
        tkhdP.append(be32(0)); tkhdP.append(be32(0))
        let tkhd = fullBox("tkhd", flags: 0x000007, tkhdP)

        var mdhdP = Data()
        mdhdP.append(be32(0)); mdhdP.append(be32(0)); mdhdP.append(be32(sampleRate)); mdhdP.append(be32(0))
        mdhdP.append(be16(0x55C4)); mdhdP.append(be16(0))
        let mdhd = fullBox("mdhd", mdhdP)

        var hdlrP = Data()
        hdlrP.append(be32(0)); hdlrP.append(contentsOf: "soun".utf8); hdlrP.append(Data(count: 12))
        hdlrP.append(contentsOf: "Sonoris Lossless\0".utf8)
        let hdlr = fullBox("hdlr", hdlrP)

        let smhd = fullBox("smhd", Data(count: 4))
        let urlBox = fullBox("url ", flags: 1, Data())
        var drefP = Data(); drefP.append(be32(1)); drefP.append(urlBox)
        let dinf = box("dinf", fullBox("dref", drefP))

        let sampleEntry: Data
        switch codec {
        case .alac:
            // AudioToolbox returns 256 bytes (24-byte ALACSpecificConfig + 232 zero bytes).
            // ISO BMFF / Apple AVPlayer requires exact 24-byte ALACSpecificConfig inside fullBox("alac") + sampleSize=16.
            var alacP = Data()
            alacP.append(Data(count: 6)); alacP.append(be16(1))
            alacP.append(Data(count: 8)); alacP.append(be16(UInt16(channels))); alacP.append(be16(16))
            alacP.append(Data(count: 4))
            let sr16: UInt32 = sampleRate <= 65535 ? (sampleRate << 16) : (48_000 << 16)
            alacP.append(be32(sr16))
            alacP.append(fullBox("alac", version: 0, flags: 0, Data(cookie.prefix(24))))
            sampleEntry = box("alac", alacP)
        case .flac:
            // ISO BMFF `fLaC` AudioSampleEntry + AudioToolbox `dfLa` child box.
            var flacP = Data()
            flacP.append(Data(count: 6)); flacP.append(be16(1))
            flacP.append(Data(count: 8)); flacP.append(be16(UInt16(channels))); flacP.append(be16(24))
            flacP.append(Data(count: 4))
            let sr16: UInt32 = sampleRate <= 65535 ? (sampleRate << 16) : 0
            flacP.append(be32(sr16))
            flacP.append(cookie)
            sampleEntry = box("fLaC", flacP)
        }

        var stsdP = Data(); stsdP.append(be32(1)); stsdP.append(sampleEntry)
        let stsd = fullBox("stsd", stsdP)
        let emptyFull = { (t: String) -> Data in fullBox(t, be32(0)) }
        var stblP = Data()
        stblP.append(stsd); stblP.append(emptyFull("stts")); stblP.append(emptyFull("stsc"))
        stblP.append(fullBox("stsz", be32(0) + be32(0))); stblP.append(emptyFull("stco"))
        let minf = box("minf", smhd + dinf + box("stbl", stblP))
        let trak = box("trak", tkhd + box("mdia", mdhd + hdlr + minf))

        var trexP = Data()
        trexP.append(be32(1)); trexP.append(be32(1)); trexP.append(be32(0)); trexP.append(be32(0)); trexP.append(be32(0))
        let mvex = box("mvex", fullBox("trex", trexP))
        let moov = box("moov", mvhd + trak + mvex)
        return ftyp + moov
    }

    /// Single-allocation 112-byte ISO BMFF moof + mdat fragment builder (replaces ~22 Data concat allocs/fragment).
    private static func buildMediaFragment(seqNum: UInt32, baseDecodeTime: UInt64, sampleDuration: UInt32, packet: Data) -> Data {
        // Sizes: mfhd=16, tfhd=20, tfdt=20, trun=24 => traf=8+64=72 => moof=8+16+72=96 => dataOffset=104, mdatHdr=8 => total hdr=104
        let moofSize: UInt32 = 96
        let trafSize: UInt32 = 72
        let dataOffset: UInt32 = moofSize + 8
        let mdatSize = UInt32(8 + packet.count)
        var out = Data(count: Int(dataOffset) + packet.count)
        out.withUnsafeMutableBytes { raw in
            guard let p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            @inline(__always) func w32(_ off: Int, _ v: UInt32) {
                p[off] = UInt8(truncatingIfNeeded: v >> 24); p[off + 1] = UInt8(truncatingIfNeeded: v >> 16)
                p[off + 2] = UInt8(truncatingIfNeeded: v >> 8); p[off + 3] = UInt8(truncatingIfNeeded: v)
            }
            @inline(__always) func w64(_ off: Int, _ v: UInt64) {
                w32(off, UInt32(truncatingIfNeeded: v >> 32)); w32(off + 4, UInt32(truncatingIfNeeded: v))
            }
            @inline(__always) func wTag(_ off: Int, _ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) {
                p[off] = a; p[off + 1] = b; p[off + 2] = c; p[off + 3] = d
            }
            // moof (0..96)
            w32(0, moofSize); wTag(4, 0x6D, 0x6F, 0x6F, 0x66)
            // mfhd (8..24)
            w32(8, 16); wTag(12, 0x6D, 0x66, 0x68, 0x64); w32(16, 0); w32(20, seqNum)
            // traf (24..96)
            w32(24, trafSize); wTag(28, 0x74, 0x72, 0x61, 0x66)
            // tfhd (32..52)
            w32(32, 20); wTag(36, 0x74, 0x66, 0x68, 0x64); w32(40, 0x020008); w32(44, 1); w32(48, sampleDuration)
            // tfdt v1 (52..72)
            w32(52, 20); wTag(56, 0x74, 0x66, 0x64, 0x74); w32(60, 0x0100_0000); w64(64, baseDecodeTime)
            // trun (72..96)
            w32(72, 24); wTag(76, 0x74, 0x72, 0x75, 0x6E); w32(80, 0x000201); w32(84, 1); w32(88, dataOffset); w32(92, UInt32(packet.count))
            // mdat (96..104+N)
            w32(96, mdatSize); wTag(100, 0x6D, 0x64, 0x61, 0x74)
            packet.copyBytes(to: p.advanced(by: 104), count: packet.count)
        }
        return out
    }
}
