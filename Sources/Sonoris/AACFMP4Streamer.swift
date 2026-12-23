import Foundation
import AudioToolbox

/// Hardware-accelerated 48 kHz Stereo AAC-LC (192 kbps) live encoder + ISO BMFF Fragmented MP4 (fMP4) muxer.
/// Produces an Initialization Segment (`ftyp` + `moov`) once, then 106.7 ms (`5 × 1024` sample)
/// `moof` + `mdat` media fragments (~2.5 KB each) ready for iOS Safari `ManagedMediaSource` / MSE.
final class AACFMP4Encoder: @unchecked Sendable {
    private var converter: AudioConverterRef?
    private var pcmRing: [Float] = [] // interleaved stereo float32 @ 48 kHz
    private var aacFrames: [Data] = []
    private var fragSeq: UInt32 = 1
    private var baseDecodeTime: UInt64 = 0
    private let framesPerFragment = 5 // 5 * 1024 / 48000 = 106.67 ms per fMP4 fragment
    private var encodeMsTotal: Double = 0
    private var encodeCount: UInt64 = 0

    let initSegment: Data

    init?() {
        var inDesc = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var outDesc = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var conv: AudioConverterRef?
        let st = AudioConverterNew(&inDesc, &outDesc, &conv)
        guard st == noErr, let conv else {
            NSLog("[Sonoris] AACFMP4Encoder AudioConverterNew failed: %d", st)
            return nil
        }
        var bitrate: UInt32 = 192_000
        AudioConverterSetProperty(conv, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &bitrate)
        var quality: UInt32 = kAudioConverterQuality_High
        AudioConverterSetProperty(conv, kAudioConverterCodecQuality, UInt32(MemoryLayout<UInt32>.size), &quality)
        self.converter = conv
        self.initSegment = Self.buildInitSegment(sampleRate: 48_000, channels: 2)
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
    }

    func reset() {
        pcmRing.removeAll(keepingCapacity: true)
        aacFrames.removeAll(keepingCapacity: true)
        fragSeq = 1
        baseDecodeTime = 0
        if let converter { AudioConverterReset(converter) }
    }

    var avgEncodeMs: Double {
        encodeCount > 0 ? ((encodeMsTotal / Double(encodeCount)) * 100).rounded() / 100 : 0
    }

    /// Feeds interleaved stereo Float32 PCM @ 48 kHz and returns any completed fMP4 (`moof` + `mdat`) fragments.
    func feed(interleavedStereo samples: [Float]) -> [Data] {
        guard let converter, !samples.isEmpty else { return [] }
        pcmRing.append(contentsOf: samples)
        let frameFloats = 1024 * 2
        var fragments: [Data] = []
        while pcmRing.count >= frameFloats {
            let chunk = Array(pcmRing.prefix(frameFloats))
            pcmRing.removeFirst(frameFloats)
            let t0 = CFAbsoluteTimeGetCurrent()
            if let aac = encodeOneAACFrame(converter: converter, stereo1024: chunk) {
                encodeMsTotal += (CFAbsoluteTimeGetCurrent() - t0) * 1000
                encodeCount += 1
                aacFrames.append(aac)
                if aacFrames.count >= framesPerFragment {
                    let frag = Self.buildFragment(seq: fragSeq, baseDecodeTime: baseDecodeTime, frames: aacFrames)
                    fragSeq &+= 1
                    baseDecodeTime += UInt64(aacFrames.count * 1024)
                    aacFrames.removeAll(keepingCapacity: true)
                    fragments.append(frag)
                }
            }
        }
        return fragments
    }

    private final class FeedBox {
        var data: [Float]
        var consumed = false
        init(_ data: [Float]) { self.data = data }
    }

    private func encodeOneAACFrame(converter: AudioConverterRef, stereo1024: [Float]) -> Data? {
        let maxOut = 2048
        var outBytes = Data(count: maxOut)
        var outPackets: UInt32 = 1
        var pktDesc = AudioStreamPacketDescription()
        let box = FeedBox(stereo1024)
        let status: OSStatus = outBytes.withUnsafeMutableBytes { rawOut in
            var outList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(maxOut), mData: rawOut.baseAddress)
            )
            return withExtendedLifetime(box) {
                let userData = Unmanaged.passUnretained(box).toOpaque()
                return AudioConverterFillComplexBuffer(
                    converter,
                    { (_, ioNumPackets, ioData, _, inUserData) -> OSStatus in
                        guard let inUserData else { ioNumPackets.pointee = 0; return noErr }
                        let b = Unmanaged<FeedBox>.fromOpaque(inUserData).takeUnretainedValue()
                        if b.consumed {
                            ioNumPackets.pointee = 0
                            return 100 // no more input right now
                        }
                        b.consumed = true
                        let byteCount = UInt32(b.data.count * MemoryLayout<Float>.size)
                        ioNumPackets.pointee = UInt32(b.data.count / 2)
                        b.data.withUnsafeMutableBytes { ptr in
                            ioData.pointee.mNumberBuffers = 1
                            ioData.pointee.mBuffers.mNumberChannels = 2
                            ioData.pointee.mBuffers.mDataByteSize = byteCount
                            ioData.pointee.mBuffers.mData = ptr.baseAddress
                        }
                        return noErr
                    },
                    userData,
                    &outPackets,
                    &outList,
                    &pktDesc
                )
            }
        }
        guard (status == noErr || status == 100), outPackets == 1, pktDesc.mDataByteSize > 0 else { return nil }
        let start = Int(pktDesc.mStartOffset)
        let len = Int(pktDesc.mDataByteSize)
        guard start + len <= outBytes.count else { return nil }
        return outBytes.subdata(in: start..<(start + len))
    }

    // MARK: - Minimal Standards-Compliant ISO BMFF (fMP4) Box Builders

    private static func u16(_ v: UInt16) -> Data { var b = v.bigEndian; return Data(bytes: &b, count: 2) }
    private static func u32(_ v: UInt32) -> Data { var b = v.bigEndian; return Data(bytes: &b, count: 4) }
    private static func u64(_ v: UInt64) -> Data { var b = v.bigEndian; return Data(bytes: &b, count: 8) }

    private static func box(_ type: String, _ payload: Data) -> Data {
        var d = Data(capacity: 8 + payload.count)
        d.append(u32(UInt32(8 + payload.count)))
        d.append(contentsOf: type.utf8.prefix(4))
        d.append(payload)
        return d
    }

    private static func fullBox(_ type: String, version: UInt8 = 0, flags: UInt32 = 0, _ payload: Data) -> Data {
        var body = Data(capacity: 4 + payload.count)
        body.append(u32((UInt32(version) << 24) | (flags & 0x00FF_FFFF)))
        body.append(payload)
        return box(type, body)
    }

    private static func buildInitSegment(sampleRate: UInt32, channels: UInt16) -> Data {
        // ftyp: isom / iso5 / mp41 / dash
        var ftypBody = Data()
        ftypBody.append(contentsOf: "isom".utf8)
        ftypBody.append(u32(0x0000_0200))
        ftypBody.append(contentsOf: "isomiso5mp41dash".utf8)
        let ftyp = box("ftyp", ftypBody)

        // mvhd (version 0)
        var mvhdBody = Data()
        mvhdBody.append(u32(0)); mvhdBody.append(u32(0)) // creation, modification
        mvhdBody.append(u32(sampleRate)) // timescale
        mvhdBody.append(u32(0)) // duration = 0 (live)
        mvhdBody.append(u32(0x0001_0000)) // rate 1.0
        mvhdBody.append(u16(0x0100)) // volume 1.0
        mvhdBody.append(Data(count: 10)) // reserved
        let unityMatrix: [UInt32] = [0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000]
        for v in unityMatrix { mvhdBody.append(u32(v)) }
        mvhdBody.append(Data(count: 24)) // pre_defined
        mvhdBody.append(u32(2)) // next_track_ID
        let mvhd = fullBox("mvhd", mvhdBody)

        // tkhd (flags=3: enabled + in_movie)
        var tkhdBody = Data()
        tkhdBody.append(u32(0)); tkhdBody.append(u32(0))
        tkhdBody.append(u32(1)) // track_ID
        tkhdBody.append(u32(0)) // reserved
        tkhdBody.append(u32(0)) // duration
        tkhdBody.append(Data(count: 8)) // reserved
        tkhdBody.append(u16(0)); tkhdBody.append(u16(0)) // layer, alt_group
        tkhdBody.append(u16(0x0100)); tkhdBody.append(u16(0)) // volume 1.0, reserved
        for v in unityMatrix { tkhdBody.append(u32(v)) }
        tkhdBody.append(u32(0)); tkhdBody.append(u32(0)) // width, height
        let tkhd = fullBox("tkhd", flags: 3, tkhdBody)

        // mdhd
        var mdhdBody = Data()
        mdhdBody.append(u32(0)); mdhdBody.append(u32(0))
        mdhdBody.append(u32(sampleRate)) // timescale
        mdhdBody.append(u32(0)) // duration
        mdhdBody.append(u16(0x55C4)) // language 'und'
        mdhdBody.append(u16(0))
        let mdhd = fullBox("mdhd", mdhdBody)

        // hdlr (soun)
        var hdlrBody = Data()
        hdlrBody.append(u32(0))
        hdlrBody.append(contentsOf: "soun".utf8)
        hdlrBody.append(Data(count: 12))
        hdlrBody.append(contentsOf: "SoundHandler\0".utf8)
        let hdlr = fullBox("hdlr", hdlrBody)

        // smhd + dinf(dref(url))
        let smhd = fullBox("smhd", Data(count: 4))
        let urlBox = fullBox("url ", flags: 1, Data())
        var drefBody = u32(1); drefBody.append(urlBox)
        let dinf = box("dinf", fullBox("dref", drefBody))

        // esds for AAC-LC 48 kHz Stereo: AudioSpecificConfig = [0x11, 0x90]
        // (objectType=2 AAC-LC: 00010, freqIdx=3 (48kHz): 0011, chanCfg=2: 0010, 000 -> 0001_0001 1001_0000)
        let esdsBytes: [UInt8] = [
            0x03, 0x19,             // ES_DescrTag, len 25
            0x00, 0x01, 0x00,       // ES_ID=1, flags=0
            0x04, 0x11,             // DecoderConfigDescrTag, len 17
            0x40,                   // objectTypeIndication = MPEG-4 Audio (0x40)
            0x15,                   // streamType = Audio (5<<2 | 1)
            0x00, 0x00, 0x00,       // bufferSizeDB
            0x00, 0x03, 0xE8, 0x00, // maxBitrate = 256000
            0x00, 0x02, 0xEE, 0x00, // avgBitrate = 192000
            0x05, 0x02,             // DecSpecificInfoTag, len 2
            0x11, 0x90,             // AAC-LC, 48 kHz, Stereo
            0x06, 0x01, 0x02        // SLConfigDescrTag, len 1, predefined=2
        ]
        let esds = fullBox("esds", Data(esdsBytes))

        // mp4a SampleEntry
        var mp4aBody = Data(count: 6)
        mp4aBody.append(u16(1)) // data_reference_index
        mp4aBody.append(Data(count: 8)) // reserved
        mp4aBody.append(u16(channels))
        mp4aBody.append(u16(16)) // sampleSize
        mp4aBody.append(u16(0)); mp4aBody.append(u16(0)) // pre_defined, reserved
        mp4aBody.append(u32(sampleRate << 16)) // 16.16 fixed point
        mp4aBody.append(esds)
        let mp4a = box("mp4a", mp4aBody)

        var stsdBody = u32(1); stsdBody.append(mp4a)
        let stsd = fullBox("stsd", stsdBody)
        let stts = fullBox("stts", u32(0))
        let stsc = fullBox("stsc", u32(0))
        var stszBody = u32(0); stszBody.append(u32(0))
        let stsz = fullBox("stsz", stszBody)
        let stco = fullBox("stco", u32(0))

        var stblBody = Data()
        stblBody.append(stsd); stblBody.append(stts); stblBody.append(stsc); stblBody.append(stsz); stblBody.append(stco)
        let stbl = box("stbl", stblBody)

        var minfBody = Data(); minfBody.append(smhd); minfBody.append(dinf); minfBody.append(stbl)
        let minf = box("minf", minfBody)

        var mdiaBody = Data(); mdiaBody.append(mdhd); mdiaBody.append(hdlr); mdiaBody.append(minf)
        let mdia = box("mdia", mdiaBody)

        var trakBody = Data(); trakBody.append(tkhd); trakBody.append(mdia)
        let trak = box("trak", trakBody)

        // mvex -> trex (default sample duration = 1024, flags = 0x02000000 sync)
        var trexBody = Data()
        trexBody.append(u32(1))          // track_ID
        trexBody.append(u32(1))          // default_sample_description_index
        trexBody.append(u32(1024))       // default_sample_duration
        trexBody.append(u32(0))          // default_sample_size
        trexBody.append(u32(0x0200_0000))// default_sample_flags
        let mvex = box("mvex", fullBox("trex", trexBody))

        var moovBody = Data(); moovBody.append(mvhd); moovBody.append(trak); moovBody.append(mvex)
        let moov = box("moov", moovBody)

        var out = Data(capacity: ftyp.count + moov.count)
        out.append(ftyp); out.append(moov)
        return out
    }

    private static func buildFragment(seq: UInt32, baseDecodeTime: UInt64, frames: [Data]) -> Data {
        let mfhd = fullBox("mfhd", u32(seq))
        // tfhd: flags = 0x020000 (default-base-is-moof) | 0x000008 (default-sample-duration-present)
        var tfhdBody = u32(1)
        tfhdBody.append(u32(1024))
        let tfhd = fullBox("tfhd", flags: 0x020008, tfhdBody)

        // tfdt (version 1: 64-bit baseMediaDecodeTime)
        let tfdt = fullBox("tfdt", version: 1, u64(baseDecodeTime))

        // trun: flags = 0x000001 (data-offset-present) | 0x000200 (sample-size-present)
        // Build with placeholder data_offset=0, compute exact moof size, then patch data_offset = moof.count + 8.
        func makeTrun(dataOffset: Int32) -> Data {
            var b = u32(UInt32(frames.count))
            var offBE = dataOffset.bigEndian
            b.append(Data(bytes: &offBE, count: 4))
            for f in frames { b.append(u32(UInt32(f.count))) }
            return fullBox("trun", flags: 0x000201, b)
        }

        let probeTrun = makeTrun(dataOffset: 0)
        var probeTraf = Data(); probeTraf.append(tfhd); probeTraf.append(tfdt); probeTraf.append(probeTrun)
        let probeMoofSize = 8 + mfhd.count + (8 + probeTraf.count)
        let trun = makeTrun(dataOffset: Int32(probeMoofSize + 8))

        var trafBody = Data(); trafBody.append(tfhd); trafBody.append(tfdt); trafBody.append(trun)
        let traf = box("traf", trafBody)
        var moofBody = Data(); moofBody.append(mfhd); moofBody.append(traf)
        let moof = box("moof", moofBody)

        var payload = Data(capacity: frames.reduce(0) { $0 + $1.count })
        for f in frames { payload.append(f) }
        let mdat = box("mdat", payload)

        var out = Data(capacity: moof.count + mdat.count)
        out.append(moof); out.append(mdat)
        return out
    }
}
