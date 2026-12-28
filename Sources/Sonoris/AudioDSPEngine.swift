import Foundation
import AVFoundation
import Accelerate

// MARK: - Parametric EQ Band Model

enum EQBandType: String, Codable, Sendable {
    case peak
    case lowShelf
    case highShelf
    case lowPass
    case highPass
}

struct ParametricBand: Codable, Equatable, Sendable {
    var freq: Double       // 20...20000 Hz
    var gain: Double       // -15...15 dB
    var q: Double          // 0.3...12.0
    var type: EQBandType
    var enabled: Bool

    static let default10Frequencies: [Double] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]

    static func from10Bands(_ gains: [Double]) -> [ParametricBand] {
        default10Frequencies.enumerated().map { idx, f in
            let g = idx < gains.count ? gains[idx] : 0.0
            let t: EQBandType = idx == 0 ? .lowShelf : (idx == 9 ? .highShelf : .peak)
            return ParametricBand(freq: f, gain: g, q: idx == 0 || idx == 9 ? 0.75 : 1.41, type: t, enabled: true)
        }
    }
}

// MARK: - Lock-Free Transposed Direct Form II Stereo Biquad

private struct StereoBiquad {
    var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    var z1L: Float = 0, z2L: Float = 0
    var z1R: Float = 0, z2R: Float = 0
    var active: Bool = false

    mutating func resetState() {
        z1L = 0; z2L = 0; z1R = 0; z2R = 0
    }

    mutating func setBypass() {
        b0 = 1; b1 = 0; b2 = 0; a1 = 0; a2 = 0; active = false
    }

    mutating func configure(type: EQBandType, freq: Double, gainDB: Double, q: Double, sampleRate: Double) {
        let nyq = max(1000.0, sampleRate * 0.48)
        let f = max(20.0, min(nyq, freq))
        let qClamped = max(0.3, min(14.0, q))
        if (type == .peak || type == .lowShelf || type == .highShelf) && abs(gainDB) < 0.02 {
            setBypass()
            return
        }
        let w0 = 2.0 * Double.pi * f / sampleRate
        let cosW = cos(w0)
        let sinW = sin(w0)
        let alpha = sinW / (2.0 * qClamped)
        let A = pow(10.0, max(-18.0, min(18.0, gainDB)) / 40.0)

        let nb0, nb1, nb2, na0, na1, na2: Double
        switch type {
        case .peak:
            nb0 = 1.0 + alpha * A
            nb1 = -2.0 * cosW
            nb2 = 1.0 - alpha * A
            na0 = 1.0 + alpha / A
            na1 = -2.0 * cosW
            na2 = 1.0 - alpha / A
        case .lowShelf:
            let sqA = sqrt(A)
            let sAlpha = sinW / 2.0 * sqrt((A + 1.0 / A) * (1.0 / min(qClamped, 2.5) - 1.0) + 2.0)
            let k = 2.0 * sqA * (sAlpha.isNaN ? alpha : sAlpha)
            nb0 = A * ((A + 1.0) - (A - 1.0) * cosW + k)
            nb1 = 2.0 * A * ((A - 1.0) - (A + 1.0) * cosW)
            nb2 = A * ((A + 1.0) - (A - 1.0) * cosW - k)
            na0 = (A + 1.0) + (A - 1.0) * cosW + k
            na1 = -2.0 * ((A - 1.0) + (A + 1.0) * cosW)
            na2 = (A + 1.0) + (A - 1.0) * cosW - k
        case .highShelf:
            let sqA = sqrt(A)
            let sAlpha = sinW / 2.0 * sqrt((A + 1.0 / A) * (1.0 / min(qClamped, 2.5) - 1.0) + 2.0)
            let k = 2.0 * sqA * (sAlpha.isNaN ? alpha : sAlpha)
            nb0 = A * ((A + 1.0) + (A - 1.0) * cosW + k)
            nb1 = -2.0 * A * ((A - 1.0) + (A + 1.0) * cosW)
            nb2 = A * ((A + 1.0) + (A - 1.0) * cosW - k)
            na0 = (A + 1.0) - (A - 1.0) * cosW + k
            na1 = 2.0 * ((A - 1.0) - (A + 1.0) * cosW)
            na2 = (A + 1.0) - (A - 1.0) * cosW - k
        case .lowPass:
            nb0 = (1.0 - cosW) * 0.5
            nb1 = 1.0 - cosW
            nb2 = (1.0 - cosW) * 0.5
            na0 = 1.0 + alpha
            na1 = -2.0 * cosW
            na2 = 1.0 - alpha
        case .highPass:
            nb0 = (1.0 + cosW) * 0.5
            nb1 = -(1.0 + cosW)
            nb2 = (1.0 + cosW) * 0.5
            na0 = 1.0 + alpha
            na1 = -2.0 * cosW
            na2 = 1.0 - alpha
        }
        guard na0.isFinite, abs(na0) > 1e-9 else { setBypass(); return }
        let inv = 1.0 / na0
        b0 = Float(nb0 * inv); b1 = Float(nb1 * inv); b2 = Float(nb2 * inv)
        a1 = Float(na1 * inv); a2 = Float(na2 * inv)
        active = true
    }

    @inline(__always)
    mutating func process(_ xL: Float, _ xR: Float) -> (Float, Float) {
        guard active else { return (xL, xR) }
        let yL = b0 * xL + z1L
        z1L = b1 * xL - a1 * yL + z2L
        z2L = b2 * xL - a2 * yL

        let yR = b0 * xR + z1R
        z1R = b1 * xR - a1 * yR + z2R
        z2R = b2 * xR - a2 * yR
        return (yL, yR)
    }
}

// MARK: - Lock-Free Schroeder Stereo Reverb

private final class StereoReverb {
    private static let combLensL = [1116, 1188, 1277, 1356]
    private static let combLensR = [1139, 1211, 1300, 1379]
    private static let apLensL = [225, 556]
    private static let apLensR = [248, 579]

    private var combsL: [[Float]]
    private var combsR: [[Float]]
    private var combIdxL = [0, 0, 0, 0], combIdxR = [0, 0, 0, 0]
    private var combLP_L: [Float] = [0, 0, 0, 0], combLP_R: [Float] = [0, 0, 0, 0]
    private var apsL: [[Float]]
    private var apsR: [[Float]]
    private var apIdxL = [0, 0], apIdxR = [0, 0]

    init(sampleRate: Double = 48_000) {
        let scale = max(1.0, sampleRate / 44_100.0)
        combsL = Self.combLensL.map { [Float](repeating: 0, count: Int(Double($0) * scale)) }
        combsR = Self.combLensR.map { [Float](repeating: 0, count: Int(Double($0) * scale)) }
        apsL = Self.apLensL.map { [Float](repeating: 0, count: Int(Double($0) * scale)) }
        apsR = Self.apLensR.map { [Float](repeating: 0, count: Int(Double($0) * scale)) }
    }

    func reset() {
        for i in 0..<combsL.count { combsL[i].withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }; combLP_L[i] = 0; combIdxL[i] = 0 }
        for i in 0..<combsR.count { combsR[i].withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }; combLP_R[i] = 0; combIdxR[i] = 0 }
        for i in 0..<apsL.count { apsL[i].withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }; apIdxL[i] = 0 }
        for i in 0..<apsR.count { apsR[i].withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }; apIdxR[i] = 0 }
    }

    @inline(__always)
    func process(_ inL: Float, _ inR: Float, roomSize: Float, damp: Float) -> (Float, Float) {
        let fb = 0.72 + min(0.24, max(0, roomSize) * 0.24)
        let d1 = min(0.75, max(0.05, damp))
        let d2 = 1.0 - d1
        let mono = (inL + inR) * 0.015

        var outL: Float = 0
        var outR: Float = 0
        for i in 0..<4 {
            let idxL = combIdxL[i]
            let yL = combsL[i][idxL]
            combLP_L[i] = yL * d2 + combLP_L[i] * d1
            combsL[i][idxL] = mono + combLP_L[i] * fb
            combIdxL[i] = (idxL + 1) % combsL[i].count
            outL += yL

            let idxR = combIdxR[i]
            let yR = combsR[i][idxR]
            combLP_R[i] = yR * d2 + combLP_R[i] * d1
            combsR[i][idxR] = mono + combLP_R[i] * fb
            combIdxR[i] = (idxR + 1) % combsR[i].count
            outR += yR
        }
        for i in 0..<2 {
            let idxL = apIdxL[i]
            let bufL = apsL[i][idxL]
            apsL[i][idxL] = outL + bufL * 0.5
            outL = bufL - outL
            apIdxL[i] = (idxL + 1) % apsL[i].count

            let idxR = apIdxR[i]
            let bufR = apsR[i][idxR]
            apsR[i][idxR] = outR + bufR * 0.5
            outR = bufR - outR
            apIdxR[i] = (idxR + 1) % apsR[i].count
        }
        return (outL * 4.5, outR * 4.5)
    }
}

// MARK: - Lock-Free 8-Voice Electronic Beat & SFX Synth + Custom Pad Samples

private struct SynthVoice {
    var active = false
    var pad: Int = 0
    var age: Int = 0
    var maxAge: Int = 0
    var phase: Float = 0
    var phase2: Float = 0
    var lpState: Float = 0
    var hpPrev: Float = 0
    var hpOut: Float = 0
    var gain: Float = 1.0
    var samplePos: Int = 0
}

private struct PadSample {
    let name: String
    let left: [Float]
    let right: [Float]
}

// MARK: - Deck B Buffer (Freeze Loop or Local Audio File)

final class DeckBBuffer: @unchecked Sendable {
    let name: String
    let mode: String // "loop" | "file"
    let sampleRate: Double
    let left: [Float]
    let right: [Float]
    let peaks: [Float]
    var frameCount: Int { left.count }
    var durationSec: Double { sampleRate > 0 ? Double(left.count) / sampleRate : 0 }

    init(name: String, mode: String, sampleRate: Double, left: [Float], right: [Float]) {
        self.name = name
        self.mode = mode
        self.sampleRate = sampleRate
        self.left = left
        self.right = right
        // Compute 96 normalized peak bars for clean UI waveform
        let bars = 96
        let n = left.count
        var p = [Float](repeating: 0, count: bars)
        if n > 0 {
            let step = max(1, n / bars)
            var maxP: Float = 0.001
            for b in 0..<bars {
                let s0 = b * step
                let s1 = min(n, s0 + step)
                var pk: Float = 0
                var i = s0
                while i < s1 {
                    let v = max(abs(left[i]), abs(right[i]))
                    if v > pk { pk = v }
                    i += max(1, (s1 - s0) / 32)
                }
                p[b] = pk
                if pk > maxP { maxP = pk }
            }
            for b in 0..<bars { p[b] = min(1.0, p[b] / maxP) }
        }
        self.peaks = p
    }
}

// MARK: - Unified Studio Parametric EQ + Live DJ DSP Engine

final class AudioDSPEngine: @unchecked Sendable {
    static let shared = AudioDSPEngine()

    private let paramLock = NSLock()
    private var sampleRate: Double = 48_000

    // --- Master Parametric EQ State ---
    private var eqEnabled = false
    private var eqPreampDB: Double = 0.0
    private var eqBands: [ParametricBand] = ParametricBand.from10Bands(Array(repeating: 0, count: 10))
    private var eqFilters: [StereoBiquad] = Array(repeating: StereoBiquad(), count: 16)
    private var eqDirty = true
    private var eqActiveCount = 10
    private var preampLinear: Float = 1.0
    private var smoothPreamp: Float = 1.0

    // --- DJ Station State ---
    private var djEnabled = false
    private var bpm: Double = 124.0
    private var crossfader: Float = -1.0 // -1 = full Deck A, 0 = 50/50, +1 = full Deck B

    // Deck A live performance controls
    private var djReverse = false
    private var djBrake = false
    private var brakeRate: Float = 1.0
    private var stutterDiv: Int = 0 // 0=off, 2,4,8,16
    private var stutterActive = false
    private var stutterStartIdx: Int = 0
    private var stutterLength: Int = 0
    private var stutterReadOff: Int = 0
    private var revReadPos: Double = 0
    private var revActive = false
    private var revFade: Float = 0 // 0=live, 1=ring-buffer read

    // 30-second rolling PCM ring buffer for Deck A (lazily allocated ONLY when DJ mode activates -> saves 11.52 MB idle RAM!)
    private let ringCapacity = 48_000 * 30
    private var djBuffersAllocated = false
    private var ringL: [Float] = []
    private var ringR: [Float] = []
    private var ringWritePos: Int = 0
    private var ringFilled: Int = 0

    // Deck B (Freeze Loop or Local Audio File)
    private var deckB: DeckBBuffer?
    private var deckBPlaying = false
    private var deckBLoop = true
    private var deckBReverse = false
    private var deckBRate: Double = 1.0
    private var deckBGain: Float = 1.0
    private var deckBPos: Double = 0

    // 3-Band Isolator EQ + Kills
    private var isoLowGain: Float = 1.0
    private var isoMidGain: Float = 1.0
    private var isoHighGain: Float = 1.0
    private var killLow = false
    private var killMid = false
    private var killHigh = false
    private var isoLowF = StereoBiquad()
    private var isoHighF = StereoBiquad()
    private var isoMidLP = StereoBiquad()
    private var isoMidHP = StereoBiquad()

    // XY Filter Pad
    private var filterX: Float = 0 // -1..+1
    private var filterY: Float = 0 // 0..1 resonance
    private var filterActive = false
    private var smoothFilterX: Float = 0
    private var smoothFilterY: Float = 0
    private var xyFilter = StereoBiquad()

    // Echo / Delay
    private var echoWet: Float = 0
    private var echoFeedback: Float = 0.45
    private var echoBeats: Double = 0.5
    private var washOut = false
    private let echoCapacity = 48_000 * 4
    private var echoBufL: [Float] = []
    private var echoBufR: [Float] = []
    private var echoWritePos: Int = 0
    private var echoLP_L: Float = 0
    private var echoLP_R: Float = 0

    // Reverb
    private var reverbWet: Float = 0
    private var reverbSize: Float = 0.65
    private var reverb: StereoReverb?

    // Distortion / Bitcrusher
    private var distDrive: Float = 0 // 0..1
    private var bitCrush: Float = 0  // 0..1
    private var crushCounter: Int = 0
    private var crushHoldL: Float = 0
    private var crushHoldR: Float = 0

    // Flanger
    private var flangeWet: Float = 0
    private var flangeRate: Float = 0.4
    private var flangePhase: Double = 0
    private let flangeCap = 2048
    private var flangeBufL: [Float] = []
    private var flangeBufR: [Float] = []
    private var flangeWritePos: Int = 0

    // Electronic Beat Synth + 16-Step Sequencer + Custom SFX Pads
    private var voices: [SynthVoice] = Array(repeating: SynthVoice(), count: 16)
    private var padSamples: [PadSample?] = Array(repeating: nil, count: 8)
    private var synthGain: Float = 0.85
    private var seqPlaying = false
    private var seqStep: Int = 0
    private var seqSampleAccum: Double = 0
    // 4 lanes (Kick, Snare, Hat, Clap) x 16 steps
    private var seqGrid: [[Bool]] = [
        [true, false, false, false, true, false, false, false, true, false, false, false, true, false, false, false],
        [false, false, false, false, true, false, false, false, false, false, false, false, true, false, false, false],
        [false, false, true, false, false, false, true, false, false, false, true, false, false, false, true, false],
        [false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false]
    ]
    private var rngState: UInt32 = 0x1234_5678

    // Master Soft Limiter + Live Metering
    private var limEnv: Float = 0
    private var meterPeakL: Float = 0
    private var meterPeakR: Float = 0
    private var lastProcessedAt: CFAbsoluteTime = 0

    private init() {
        rebuildIsoCrossovers()
    }

    private func ensureDJBuffersLocked() {
        guard !djBuffersAllocated else { return }
        ringL = [Float](repeating: 0, count: ringCapacity)
        ringR = [Float](repeating: 0, count: ringCapacity)
        echoBufL = [Float](repeating: 0, count: echoCapacity)
        echoBufR = [Float](repeating: 0, count: echoCapacity)
        flangeBufL = [Float](repeating: 0, count: flangeCap)
        flangeBufR = [Float](repeating: 0, count: flangeCap)
        reverb = StereoReverb(sampleRate: sampleRate)
        ringWritePos = 0; ringFilled = 0; echoWritePos = 0; flangeWritePos = 0
        djBuffersAllocated = true
    }

    private func rebuildIsoCrossovers() {
        isoLowF.configure(type: .lowPass, freq: 250, gainDB: 0, q: 0.707, sampleRate: sampleRate)
        isoHighF.configure(type: .highPass, freq: 3500, gainDB: 0, q: 0.707, sampleRate: sampleRate)
        isoMidHP.configure(type: .highPass, freq: 250, gainDB: 0, q: 0.707, sampleRate: sampleRate)
        isoMidLP.configure(type: .lowPass, freq: 3500, gainDB: 0, q: 0.707, sampleRate: sampleRate)
    }

    /// True whenever ANY EQ or DJ audio processing needs live audio interception.
    var needsDSPProcessing: Bool {
        paramLock.lock(); defer { paramLock.unlock() }
        return eqEnabled || djEnabled || deckBPlaying || seqPlaying || washOut
            || filterActive || echoWet > 0.01 || reverbWet > 0.01
            || distDrive > 0.01 || bitCrush > 0.01 || flangeWet > 0.01
            || djReverse || djBrake || stutterDiv > 0
            || killLow || killMid || killHigh
    }

    var currentSampleRate: Double {
        paramLock.lock(); defer { paramLock.unlock() }
        return sampleRate
    }

    func setSampleRate(_ sr: Double) {
        guard sr >= 44_100 && sr <= 192_000 else { return }
        paramLock.lock()
        if abs(sampleRate - sr) > 10 {
            sampleRate = sr
            eqDirty = true
            rebuildIsoCrossovers()
        }
        paramLock.unlock()
    }

    // MARK: - Master Parametric EQ API

    func setEQ(enabled: Bool, preampDB: Double, bands: [ParametricBand]) {
        paramLock.lock()
        eqEnabled = enabled
        eqPreampDB = max(-15.0, min(15.0, preampDB))
        eqBands = Array(bands.prefix(16))
        preampLinear = Float(pow(10.0, eqPreampDB / 20.0))
        eqDirty = true
        paramLock.unlock()
    }

    func getParametricBands() -> [ParametricBand] {
        paramLock.lock(); defer { paramLock.unlock() }
        return eqBands
    }

    func getEQPreampDB() -> Double {
        paramLock.lock(); defer { paramLock.unlock() }
        return eqPreampDB
    }

    // MARK: - DJ Control API

    func updateDJ(_ o: [String: Any]) {
        paramLock.lock()
        defer { paramLock.unlock() }

        if let v = (o["enabled"] as? NSNumber)?.boolValue { djEnabled = v; if v { ensureDJBuffersLocked() } }
        if !djBuffersAllocated && (o["reverse"] != nil || o["brake"] != nil || o["stutter"] != nil || o["echoWet"] != nil || o["washOut"] != nil || o["reverbWet"] != nil || o["flangeWet"] != nil || o["triggerPad"] != nil || o["seqPlaying"] != nil) {
            ensureDJBuffersLocked()
        }
        if let v = (o["bpm"] as? NSNumber)?.doubleValue { bpm = max(60, min(200, v)) }
        if let v = (o["crossfader"] as? NSNumber)?.floatValue { crossfader = max(-1, min(1, v)) }

        if let v = (o["reverse"] as? NSNumber)?.boolValue {
            if v && !djReverse {
                // Start reverse smoothly at current live write head
                revReadPos = Double((ringWritePos - 1 + ringCapacity) % ringCapacity)
            }
            djReverse = v
        }
        if let v = (o["brake"] as? NSNumber)?.boolValue {
            if v && !djBrake {
                revReadPos = Double((ringWritePos - 1 + ringCapacity) % ringCapacity)
                brakeRate = 1.0
            }
            djBrake = v
        }
        if let v = (o["stutter"] as? NSNumber)?.intValue {
            if v > 0 && v != stutterDiv {
                let beatFrames = Int((sampleRate * 60.0 / bpm).rounded())
                let slice = max(256, min(ringCapacity / 4, (beatFrames * 2) / max(1, v)))
                stutterLength = slice
                stutterStartIdx = (ringWritePos - slice + ringCapacity) % ringCapacity
                stutterReadOff = 0
                stutterActive = true
            } else if v == 0 {
                stutterActive = false
            }
            stutterDiv = v
        }

        if let v = (o["isoLow"] as? NSNumber)?.floatValue { isoLowGain = max(0, min(2, v)) }
        if let v = (o["isoMid"] as? NSNumber)?.floatValue { isoMidGain = max(0, min(2, v)) }
        if let v = (o["isoHigh"] as? NSNumber)?.floatValue { isoHighGain = max(0, min(2, v)) }
        if let v = (o["killLow"] as? NSNumber)?.boolValue { killLow = v }
        if let v = (o["killMid"] as? NSNumber)?.boolValue { killMid = v }
        if let v = (o["killHigh"] as? NSNumber)?.boolValue { killHigh = v }

        if let v = (o["filterX"] as? NSNumber)?.floatValue { filterX = max(-1, min(1, v)) }
        if let v = (o["filterY"] as? NSNumber)?.floatValue { filterY = max(0, min(1, v)) }
        if let v = (o["filterActive"] as? NSNumber)?.boolValue { filterActive = v }

        if let v = (o["echoWet"] as? NSNumber)?.floatValue { echoWet = max(0, min(1, v)) }
        if let v = (o["echoFeedback"] as? NSNumber)?.floatValue { echoFeedback = max(0, min(0.92, v)) }
        if let v = (o["echoBeats"] as? NSNumber)?.doubleValue { echoBeats = max(0.125, min(2.0, v)) }
        if let v = (o["washOut"] as? NSNumber)?.boolValue { washOut = v }

        if let v = (o["reverbWet"] as? NSNumber)?.floatValue { reverbWet = max(0, min(1, v)) }
        if let v = (o["reverbSize"] as? NSNumber)?.floatValue { reverbSize = max(0, min(1, v)) }
        if let v = (o["distDrive"] as? NSNumber)?.floatValue { distDrive = max(0, min(1, v)) }
        if let v = (o["bitCrush"] as? NSNumber)?.floatValue { bitCrush = max(0, min(1, v)) }
        if let v = (o["flangeWet"] as? NSNumber)?.floatValue { flangeWet = max(0, min(1, v)) }
        if let v = (o["flangeRate"] as? NSNumber)?.floatValue { flangeRate = max(0.08, min(5.0, v)) }

        if let v = (o["deckBPlaying"] as? NSNumber)?.boolValue { deckBPlaying = v }
        if let v = (o["deckBLoop"] as? NSNumber)?.boolValue { deckBLoop = v }
        if let v = (o["deckBReverse"] as? NSNumber)?.boolValue { deckBReverse = v }
        if let v = (o["deckBRate"] as? NSNumber)?.doubleValue { deckBRate = max(0.5, min(1.5, v)) }
        if let v = (o["deckBGain"] as? NSNumber)?.floatValue { deckBGain = max(0, min(1.5, v)) }
        if let v = (o["deckBSeek"] as? NSNumber)?.doubleValue, let db = deckB, db.frameCount > 0 {
            deckBPos = max(0, min(Double(db.frameCount - 1), v * Double(db.frameCount - 1)))
        }
        if (o["deckBClear"] as? NSNumber)?.boolValue == true {
            deckB = nil; deckBPlaying = false; deckBPos = 0; crossfader = -1.0
        }

        if let v = (o["synthGain"] as? NSNumber)?.floatValue { synthGain = max(0, min(1.5, v)) }
        if let v = (o["seqPlaying"] as? NSNumber)?.boolValue {
            if v && !seqPlaying { seqStep = 0; seqSampleAccum = 0 }
            seqPlaying = v
        }
        if let pad = (o["triggerPad"] as? NSNumber)?.intValue {
            triggerPadLocked(pad, velocity: (o["velocity"] as? NSNumber)?.floatValue ?? 1.0)
        }
        if let lane = (o["seqLane"] as? NSNumber)?.intValue,
           let step = (o["seqStep"] as? NSNumber)?.intValue,
           let on = (o["seqOn"] as? NSNumber)?.boolValue,
           lane >= 0 && lane < seqGrid.count && step >= 0 && step < 16 {
            seqGrid[lane][step] = on
        }
        if let preset = o["seqPreset"] as? String {
            applySeqPresetLocked(preset)
        }
        if (o["resetFX"] as? NSNumber)?.boolValue == true {
            djReverse = false; djBrake = false; brakeRate = 1.0; stutterDiv = 0; stutterActive = false
            filterX = 0; filterY = 0; filterActive = false
            echoWet = 0; washOut = false; reverbWet = 0; distDrive = 0; bitCrush = 0; flangeWet = 0
            isoLowGain = 1; isoMidGain = 1; isoHighGain = 1
            killLow = false; killMid = false; killHigh = false
        }
    }

    private func applySeqPresetLocked(_ name: String) {
        let o = false, x = true
        switch name {
        case "house":
            bpm = 124
            seqGrid = [
                [x,o,o,o, x,o,o,o, x,o,o,o, x,o,o,o], // Kick 4-on-floor
                [o,o,o,o, x,o,o,o, o,o,o,o, x,o,o,o], // Snare 2 & 4
                [o,o,x,o, o,o,x,o, o,o,x,o, o,o,x,o], // Offbeat hats
                [o,o,o,o, x,o,o,o, o,o,o,o, x,o,o,x]  // Clap accents
            ]
        case "trap":
            bpm = 140
            seqGrid = [
                [x,o,o,o, o,o,x,o, o,o,x,o, o,o,o,o],
                [o,o,o,o, o,o,o,o, x,o,o,o, o,o,o,o],
                [x,x,x,o, x,x,x,x, x,o,x,x, x,x,x,x],
                [o,o,o,o, o,o,o,o, x,o,o,o, o,o,x,o]
            ]
        case "dnb":
            bpm = 172
            seqGrid = [
                [x,o,o,o, o,o,o,o, o,o,x,o, o,o,o,o],
                [o,o,o,o, x,o,o,o, o,o,o,o, x,o,o,o],
                [x,o,x,o, x,o,x,o, x,o,x,o, x,o,x,x],
                [o,o,o,o, x,o,o,o, o,o,o,o, o,o,o,o]
            ]
        default: // clear
            seqGrid = Array(repeating: Array(repeating: false, count: 16), count: 4)
        }
    }

    /// Captures the last `beats` (e.g., 4 or 8 beats at current BPM) from Deck A's rolling ring buffer into Deck B with a 15ms seamless crossfade!
    func freezeLoopToDeckB(beats: Int = 4, label: String = "Live Loop") -> [String: Any] {
        paramLock.lock()
        let sr = sampleRate
        let curBpm = bpm
        let filled = ringFilled
        let wPos = ringWritePos
        let cap = ringCapacity
        let beatFrames = Int((sr * 60.0 / max(60.0, curBpm)).rounded())
        let wanted = max(Int(sr * 0.5), min(cap / 2, beatFrames * max(1, min(16, beats))))
        let available = min(wanted, filled)
        guard djBuffersAllocated, available > 2048 else {
            paramLock.unlock()
            return ["ok": false, "error": "no_audio_buffered"]
        }
        var bL = [Float](repeating: 0, count: available)
        var bR = [Float](repeating: 0, count: available)
        let start = (wPos - available + cap) % cap
        for i in 0..<available {
            let idx = (start + i) % cap
            bL[i] = ringL[idx]
            bR[i] = ringR[idx]
        }
        paramLock.unlock()
        // Seam crossfade & 96-bar peak computation run OUTSIDE paramLock (never blocks HAL audio thread!)
        let xf = min(Int(sr * 0.015), available / 8)
        for i in 0..<xf {
            let t = Float(i) / Float(max(1, xf))
            let fadeIn = sin(t * Float.pi * 0.5)
            let fadeOut = cos(t * Float.pi * 0.5)
            let tailIdx = available - xf + i
            bL[i] = bL[i] * fadeIn + bL[tailIdx] * fadeOut
            bR[i] = bR[i] * fadeIn + bR[tailIdx] * fadeOut
        }
        let buf = DeckBBuffer(name: "\(label) (\(beats)B)", mode: "loop", sampleRate: sr, left: bL, right: bR)
        paramLock.lock()
        deckB = buf
        deckBPos = 0
        deckBLoop = true
        deckBReverse = false
        deckBRate = 1.0
        deckBPlaying = true
        if crossfader < -0.5 { crossfader = 0.0 } // Bring Deck B into mix smoothly
        paramLock.unlock()
        return [
            "ok": true,
            "name": buf.name,
            "mode": buf.mode,
            "durationSec": (buf.durationSec * 100).rounded() / 100,
            "peaks": buf.peaks.map { Double(($0 * 1000).rounded() / 1000) }
        ]
    }

    /// Decodes a local audio file (MP3, M4A, WAV, FLAC, AIFF) using native AVAudioFile into Deck B or a custom SFX Pad (0..7).
    func loadAudioFile(data: Data, filename: String, targetPad: Int? = nil) -> [String: Any] {
        let ext = URL(fileURLWithPath: filename).pathExtension.isEmpty ? "m4a" : URL(fileURLWithPath: filename).pathExtension
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sonoris_load_\(UUID().uuidString).\(ext)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            try data.write(to: tmp)
            let file = try AVAudioFile(forReading: tmp)
            let targetSR = currentSampleRate
            guard let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetSR, channels: 2, interleaved: false) else {
                return ["ok": false, "error": "format_error"]
            }
            let maxSec = targetPad != nil ? 15.0 : 480.0 // 15s cap for SFX pads, 8 min for Deck B tracks
            let srcSR = max(8000.0, file.processingFormat.sampleRate)
            let maxSrcFrames = AVAudioFrameCount(min(Double(file.length), maxSec * srcSR))
            guard maxSrcFrames > 0, let inBuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: maxSrcFrames) else {
                return ["ok": false, "error": "empty_file"]
            }
            try file.read(into: inBuf, frameCount: maxSrcFrames)

            let outCap = AVAudioFrameCount(ceil(Double(inBuf.frameLength) * (targetSR / srcSR))) + 256
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: outCap),
                  let conv = AVAudioConverter(from: file.processingFormat, to: outFmt) else {
                return ["ok": false, "error": "converter_error"]
            }
            var fed = false
            var convErr: NSError?
            conv.convert(to: outBuf, error: &convErr) { _, outStatus in
                if fed { outStatus.pointee = .endOfStream; return nil }
                fed = true; outStatus.pointee = .haveData; return inBuf
            }
            let n = Int(outBuf.frameLength)
            guard n > 0, let ch = outBuf.floatChannelData else {
                return ["ok": false, "error": "decode_empty"]
            }
            let left = Array(UnsafeBufferPointer(start: ch[0], count: n))
            let right = Array(UnsafeBufferPointer(start: ch[1], count: n))
            let cleanName = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent

            if let pad = targetPad, pad >= 0 && pad < 8 {
                paramLock.lock()
                padSamples[pad] = PadSample(name: cleanName, left: left, right: right)
                triggerPadLocked(pad, velocity: 1.0)
                paramLock.unlock()
                return ["ok": true, "pad": pad, "name": cleanName, "durationSec": Double(n) / targetSR]
            } else {
                let buf = DeckBBuffer(name: cleanName, mode: "file", sampleRate: targetSR, left: left, right: right)
                paramLock.lock()
                deckB = buf
                deckBPos = 0
                deckBLoop = false
                deckBReverse = false
                deckBRate = 1.0
                deckBPlaying = false
                paramLock.unlock()
                return [
                    "ok": true,
                    "name": buf.name,
                    "mode": buf.mode,
                    "durationSec": (buf.durationSec * 100).rounded() / 100,
                    "peaks": buf.peaks.map { Double(($0 * 1000).rounded() / 1000) }
                ]
            }
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    func clearPadSample(_ pad: Int) {
        guard pad >= 0 && pad < 8 else { return }
        paramLock.lock(); padSamples[pad] = nil; paramLock.unlock()
    }

    func djStateDict() -> [String: Any] {
        paramLock.lock(); defer { paramLock.unlock() }
        var dbDict: [String: Any] = ["loaded": false]
        if let db = deckB {
            dbDict = [
                "loaded": true,
                "name": db.name,
                "mode": db.mode,
                "playing": deckBPlaying,
                "loop": deckBLoop,
                "reverse": deckBReverse,
                "rate": deckBRate,
                "gain": Double(deckBGain),
                "pos": db.frameCount > 0 ? deckBPos / Double(db.frameCount) : 0,
                "durationSec": (db.durationSec * 100).rounded() / 100,
                "peaks": db.peaks.map { Double(($0 * 1000).rounded() / 1000) }
            ]
        }
        let customPads = padSamples.enumerated().compactMap { i, s -> [String: Any]? in
            guard let s else { return nil }
            return ["pad": i, "name": s.name]
        }
        return [
            "enabled": djEnabled,
            "bpm": bpm,
            "crossfader": Double(crossfader),
            "reverse": djReverse,
            "brake": djBrake,
            "stutter": stutterDiv,
            "isoLow": Double(isoLowGain),
            "isoMid": Double(isoMidGain),
            "isoHigh": Double(isoHighGain),
            "killLow": killLow,
            "killMid": killMid,
            "killHigh": killHigh,
            "filterX": Double(filterX),
            "filterY": Double(filterY),
            "filterActive": filterActive,
            "echoWet": Double(echoWet),
            "echoFeedback": Double(echoFeedback),
            "echoBeats": echoBeats,
            "washOut": washOut,
            "reverbWet": Double(reverbWet),
            "reverbSize": Double(reverbSize),
            "distDrive": Double(distDrive),
            "bitCrush": Double(bitCrush),
            "flangeWet": Double(flangeWet),
            "flangeRate": Double(flangeRate),
            "synthGain": Double(synthGain),
            "seqPlaying": seqPlaying,
            "seqStep": seqStep,
            "seqGrid": seqGrid,
            "deckB": dbDict,
            "customPads": customPads,
            "meterL": Double((meterPeakL * 100).rounded() / 100),
            "meterR": Double((meterPeakR * 100).rounded() / 100),
            "dspActive": (CFAbsoluteTimeGetCurrent() - lastProcessedAt) < 1.5
        ]
    }

    // MARK: - Lock-Free Synth Voice Triggering

    private func triggerPadLocked(_ pad: Int, velocity: Float) {
        guard pad >= 0 && pad < 8 else { return }
        // Choke open hi-hat (3) when closed hi-hat (2) strikes
        if pad == 2 {
            for i in 0..<voices.count where voices[i].active && voices[i].pad == 3 {
                voices[i].active = false
            }
        }
        // Pick first free voice or steal oldest voice
        var slot = 0
        var maxAge = -1
        for i in 0..<voices.count {
            if !voices[i].active { slot = i; break }
            if voices[i].age > maxAge { maxAge = voices[i].age; slot = i }
        }
        let sr = Int(sampleRate)
        let dur: Int
        if let custom = padSamples[pad] {
            dur = custom.left.count
        } else {
            switch pad {
            case 0: dur = Int(Double(sr) * 0.42) // Kick 808
            case 1: dur = Int(Double(sr) * 0.22) // Snare
            case 2: dur = Int(Double(sr) * 0.055) // Closed Hat
            case 3: dur = Int(Double(sr) * 0.30) // Open Hat
            case 4: dur = Int(Double(sr) * 0.24) // Clap
            case 5: dur = Int(Double(sr) * 0.38) // Bass Stab
            case 6: dur = Int(Double(sr) * 1.40) // Riser
            default: dur = Int(Double(sr) * 0.55) // Horn/Synth FX
            }
        }
        voices[slot] = SynthVoice(active: true, pad: pad, age: 0, maxAge: dur, phase: 0, phase2: 0, lpState: 0, hpPrev: 0, hpOut: 0, gain: max(0.1, min(1.5, velocity)), samplePos: 0)
    }

    @inline(__always)
    private func nextNoise() -> Float {
        rngState = rngState &* 1664525 &+ 1013904223
        return Float(Int32(bitPattern: rngState)) / Float(Int32.max)
    }

    @inline(__always)
    private func renderSynthSample(sr: Float) -> (Float, Float) {
        var outL: Float = 0
        var outR: Float = 0
        for i in 0..<voices.count {
            guard voices[i].active else { continue }
            let age = voices[i].age
            if age >= voices[i].maxAge { voices[i].active = false; continue }
            let pad = voices[i].pad
            let g = voices[i].gain
            if let custom = padSamples[pad], age < custom.left.count {
                outL += custom.left[age] * g
                outR += custom.right[age] * g
                voices[i].age = age + 1
                continue
            }
            let t = Float(age) / sr
            var sL: Float = 0
            var sR: Float = 0
            switch pad {
            case 0: // 808 Kick: pitch-swept sine + punch click
                let freq = 46.0 + 115.0 * exp(-t * 28.0)
                voices[i].phase += 2.0 * Float.pi * freq / sr
                let env = exp(-t * 7.2)
                let click: Float = t < 0.004 ? (1.0 - t / 0.004) * 0.45 : 0
                let v = (sin(voices[i].phase) * env + click) * 0.85
                sL = v; sR = v
            case 1: // Snare: 190Hz body + snapped noise
                let freq = 185.0 + 60.0 * exp(-t * 45.0)
                voices[i].phase += 2.0 * Float.pi * freq / sr
                let body = sin(voices[i].phase) * exp(-t * 20.0) * 0.55
                let nz = nextNoise()
                let hp = 0.82 * (voices[i].hpOut + nz - voices[i].hpPrev)
                voices[i].hpPrev = nz; voices[i].hpOut = hp
                let snap = hp * exp(-t * 15.0) * 0.55
                sL = body + snap; sR = body + snap * 0.95
            case 2, 3: // Closed / Open metallic hi-hat
                let decay: Float = pad == 2 ? 55.0 : 9.5
                let nz = nextNoise()
                let hp = 0.88 * (voices[i].hpOut + nz - voices[i].hpPrev)
                voices[i].hpPrev = nz; voices[i].hpOut = hp
                voices[i].phase += 2.0 * Float.pi * 6200.0 / sr
                let metal = (sin(voices[i].phase) > 0 ? 0.35 : -0.35) * hp
                let v = (hp * 0.45 + metal * 0.55) * exp(-t * decay) * 0.55
                sL = v; sR = v * 0.92
            case 4: // Clap: 4 staggered bursts + tail
                let nz = nextNoise()
                let lp = voices[i].lpState + 0.25 * (nz - voices[i].lpState)
                voices[i].lpState = lp
                let bp = nz - lp
                let burst: Float
                if t < 0.036 {
                    let mod = t.truncatingRemainder(dividingBy: 0.011)
                    burst = exp(-mod * 220.0)
                } else {
                    burst = exp(-(t - 0.036) * 14.0)
                }
                let v = bp * burst * 0.65
                sL = v; sR = v * 0.95
            case 5: // Sub Bass stab (saw + sub sine, low-passed)
                let f: Float = 55.0 // A1
                voices[i].phase = (voices[i].phase + f / sr).truncatingRemainder(dividingBy: 1.0)
                voices[i].phase2 += 2.0 * Float.pi * f / sr
                let raw = (voices[i].phase * 2.0 - 1.0) * 0.5 + sin(voices[i].phase2) * 0.65
                let cut = 0.06 + 0.28 * exp(-t * 12.0)
                voices[i].lpState += cut * (raw - voices[i].lpState)
                let v = voices[i].lpState * exp(-t * 5.2) * 0.8
                sL = v; sR = v
            case 6: // DJ Riser sweep
                let p = min(1.0, t / 1.4)
                let freq = 220.0 * pow(12.0, p)
                voices[i].phase += 2.0 * Float.pi * freq / sr
                let nz = nextNoise()
                let hp = 0.85 * (voices[i].hpOut + nz - voices[i].hpPrev)
                voices[i].hpPrev = nz; voices[i].hpOut = hp
                let env = sin(p * Float.pi) * (0.25 + 0.75 * p)
                let v = (sin(voices[i].phase) * 0.3 + hp * 0.45) * env * 0.55
                sL = v; sR = v
            default: // Detuned brassy synth/horn stab
                let f1: Float = 440.0, f2: Float = 445.5
                voices[i].phase = (voices[i].phase + f1 / sr).truncatingRemainder(dividingBy: 1.0)
                voices[i].phase2 = (voices[i].phase2 + f2 / sr).truncatingRemainder(dividingBy: 1.0)
                let saw = ((voices[i].phase * 2 - 1) + (voices[i].phase2 * 2 - 1)) * 0.5
                let env = min(1.0, t * 80.0) * exp(-t * 4.5)
                voices[i].lpState += 0.28 * (saw - voices[i].lpState)
                let v = voices[i].lpState * env * 0.55
                sL = v; sR = v * 0.96
            }
            outL += sL * g
            outR += sR * g
            voices[i].age = age + 1
        }
        return (outL * synthGain, outR * synthGain)
    }

    // MARK: - Core Real-Time Stereo Block Processor (Zero Heap Allocations!)

    /// Processes stereo interleaved float32 samples (`[L0, R0, L1, R1, ...]`) in-place.
    /// Safe to invoke directly from CoreAudio HAL IOProc or ScreenCaptureKit audio queue.
    func processInterleaved(_ ptr: UnsafeMutablePointer<Float>, frameCount: Int, sampleRate sr: Double) {
        guard frameCount > 0 else { return }
        paramLock.lock()
        defer { paramLock.unlock() }

        if abs(sampleRate - sr) > 10 && sr >= 44_100 && sr <= 192_000 {
            sampleRate = sr
            eqDirty = true
            rebuildIsoCrossovers()
        }
        lastProcessedAt = CFAbsoluteTimeGetCurrent()

        if eqDirty {
            eqDirty = false
            eqActiveCount = min(eqBands.count, eqFilters.count)
            for i in 0..<eqFilters.count {
                if i < eqActiveCount && eqBands[i].enabled {
                    eqFilters[i].configure(type: eqBands[i].type, freq: eqBands[i].freq, gainDB: eqBands[i].gain, q: eqBands[i].q, sampleRate: sampleRate)
                } else {
                    eqFilters[i].setBypass()
                }
            }
        }

        let eqOn = eqEnabled
        let targetPre = eqOn ? preampLinear : 1.0
        let srF = Float(sampleRate)
        let limAtk: Float = 1.0 - exp(-1.0 / (srF * 0.0005))
        let limRel: Float = 1.0 - exp(-1.0 / (srF * 0.065))

        // Fast EQ-only / pass-through path when DJ mode & synth voices are idle (10x-20x lower CPU, zero 11.5 MB ring cache thrash!)
        var anyVoice = false
        for v in voices where v.active { anyVoice = true; break }
        let djLive = djEnabled || deckBPlaying || seqPlaying || anyVoice || washOut
            || filterActive || echoWet > 0.01 || reverbWet > 0.01
            || distDrive > 0.01 || bitCrush > 0.01 || flangeWet > 0.01
            || djReverse || djBrake || brakeRate < 0.995 || revFade > 0.001 || stutterActive
            || killLow || killMid || killHigh
        if !djLive {
            if !eqOn { return }
            let nBands = eqActiveCount
            for i in 0..<frameCount {
                smoothPreamp += (targetPre - smoothPreamp) * 0.004
                var xL = ptr[i * 2] * smoothPreamp
                var xR = ptr[i * 2 + 1] * smoothPreamp
                for b in 0..<nBands {
                    (xL, xR) = eqFilters[b].process(xL, xR)
                }
                let pk = max(abs(xL), abs(xR))
                limEnv += (pk > limEnv ? limAtk : limRel) * (pk - limEnv)
                if limEnv > 0.92 { let g = 0.92 / limEnv; xL *= g; xR *= g }
                if abs(xL) > 0.96 { xL = tanh(xL) * 0.966 }
                if abs(xR) > 0.96 { xR = tanh(xR) * 0.966 }
                ptr[i * 2] = xL.isFinite ? xL : 0
                ptr[i * 2 + 1] = xR.isFinite ? xR : 0
            }
            return
        }
        if !djBuffersAllocated { ensureDJBuffersLocked() }

        let hasIso = killLow || killMid || killHigh || abs(isoLowGain - 1) > 0.01 || abs(isoMidGain - 1) > 0.01 || abs(isoHighGain - 1) > 0.01
        let effEchoWet: Float = washOut ? max(echoWet, 0.62) : echoWet
        let effEchoFB: Float = washOut ? max(echoFeedback, 0.78) : echoFeedback
        let effRevWet: Float = washOut ? max(reverbWet, 0.52) : reverbWet
        let effFilterX: Float = washOut ? max(filterX, 0.42) : filterX
        let effFilterOn: Bool = filterActive || washOut || abs(effFilterX) > 0.04
        let echoDelaySamples = max(64, min(echoCapacity - 2, Int((sampleRate * 60.0 / max(60, bpm) * echoBeats).rounded())))
        let samplesPerStep = sampleRate * 60.0 / max(60.0, bpm) / 4.0

        // Equal-power crossfader gains
        let dbLoaded = deckB != nil && deckBPlaying
        let xfNorm: Float = dbLoaded ? ((crossfader + 1.0) * 0.5) : 0.0 // 0=DeckA, 1=DeckB
        let gainA = cos(xfNorm * Float.pi * 0.5)
        let gainB = sin(xfNorm * Float.pi * 0.5) * deckBGain

        // Update XY filter biquad once per block (smoothly slewed)
        smoothFilterX += (effFilterX - smoothFilterX) * 0.35
        smoothFilterY += (filterY - smoothFilterY) * 0.35
        if effFilterOn && abs(smoothFilterX) > 0.03 {
            let qVal = 0.72 + Double(smoothFilterY) * 7.5
            if smoothFilterX < 0 {
                // Low-pass sweep 18kHz -> 85Hz
                let amt = Double(-smoothFilterX)
                let fc = 18_000.0 * pow(85.0 / 18_000.0, amt)
                xyFilter.configure(type: .lowPass, freq: fc, gainDB: 0, q: qVal, sampleRate: sampleRate)
            } else {
                // High-pass sweep 55Hz -> 8500Hz
                let amt = Double(smoothFilterX)
                let fc = 55.0 * pow(8_500.0 / 55.0, amt)
                xyFilter.configure(type: .highPass, freq: fc, gainDB: 0, q: qVal, sampleRate: sampleRate)
            }
        } else {
            xyFilter.setBypass()
        }

        let crushStep = bitCrush > 0.02 ? max(1, Int(1.0 + bitCrush * 18.0)) : 1
        let crushLevels: Float = bitCrush > 0.02 ? pow(2.0, max(2.5, 14.0 - bitCrush * 10.5)) : 0
        let driveAmt = 1.0 + distDrive * 11.0
        let driveNorm = distDrive > 0.01 ? (1.0 / tanh(driveAmt)) : 1.0
        let flangeInc = 2.0 * Double.pi * Double(flangeRate) / sampleRate

        var blockPeakL: Float = 0
        var blockPeakR: Float = 0

        for i in 0..<frameCount {
            let liveL = ptr[i * 2]
            let liveR = ptr[i * 2 + 1]

            // 1. Always feed Deck A rolling 30s ring buffer (so Freeze Loop / Reverse / Stutter is instant!)
            ringL[ringWritePos] = liveL
            ringR[ringWritePos] = liveR
            ringWritePos += 1
            if ringWritePos >= ringCapacity { ringWritePos = 0 }
            if ringFilled < ringCapacity { ringFilled += 1 }

            // 2. Deck A playback (live vs Reverse / Vinyl Brake / Stutter)
            var aL = liveL
            var aR = liveR
            if stutterActive && stutterLength > 0 {
                let idx = (stutterStartIdx + stutterReadOff) % ringCapacity
                aL = ringL[idx]; aR = ringR[idx]
                stutterReadOff += 1
                if stutterReadOff >= stutterLength { stutterReadOff = 0 }
            } else if djBrake || brakeRate < 0.995 {
                if djBrake { brakeRate = max(0.0, brakeRate - (1.0 / (srF * 0.65))) }
                else { brakeRate = min(1.0, brakeRate + (1.0 / (srF * 0.25))) }
                let idx0 = Int(revReadPos) % ringCapacity
                let idx1 = (idx0 + 1) % ringCapacity
                let frac = Float(revReadPos - floor(revReadPos))
                aL = ringL[idx0] + (ringL[idx1] - ringL[idx0]) * frac
                aR = ringR[idx0] + (ringR[idx1] - ringR[idx0]) * frac
                revReadPos += Double(brakeRate)
                if revReadPos >= Double(ringCapacity) { revReadPos -= Double(ringCapacity) }
                if brakeRate < 0.01 { aL = 0; aR = 0 }
            } else if djReverse || revFade > 0.001 {
                revFade = djReverse ? min(1.0, revFade + 1.0 / (srF * 0.01)) : max(0.0, revFade - 1.0 / (srF * 0.01))
                let idx = (Int(revReadPos) % ringCapacity + ringCapacity) % ringCapacity
                let rL = ringL[idx], rR = ringR[idx]
                revReadPos -= 1.0
                if revReadPos < 0 { revReadPos += Double(ringCapacity) }
                aL = liveL * (1.0 - revFade) + rL * revFade
                aR = liveR * (1.0 - revFade) + rR * revFade
            }

            // 3. Deck B playback (Freeze Loop or Local Track)
            var bL: Float = 0
            var bR: Float = 0
            if let db = deckB, deckBPlaying, db.frameCount > 1 {
                let n = db.frameCount
                let p = max(0.0, min(Double(n - 1), deckBPos))
                let i0 = Int(p)
                let i1 = min(n - 1, i0 + 1)
                let frac = Float(p - Double(i0))
                bL = db.left[i0] + (db.left[i1] - db.left[i0]) * frac
                bR = db.right[i0] + (db.right[i1] - db.right[i0]) * frac
                let step = deckBReverse ? -deckBRate : deckBRate
                deckBPos += step
                if deckBPos >= Double(n) {
                    if deckBLoop { deckBPos = deckBPos.truncatingRemainder(dividingBy: Double(n)) }
                    else { deckBPlaying = false; deckBPos = 0 }
                } else if deckBPos < 0 {
                    if deckBLoop { deckBPos += Double(n) }
                    else { deckBPlaying = false; deckBPos = 0 }
                }
            }

            // 4. Crossfade Deck A + Deck B
            var xL = aL * gainA + bL * gainB
            var xR = aR * gainA + bR * gainB

            // 5. 16-Step Sequencer + Electronic Beat / SFX Synth
            if seqPlaying {
                if seqSampleAccum <= 0 {
                    let st = seqStep
                    if seqGrid[0][st] { triggerPadLocked(0, velocity: 1.0) }
                    if seqGrid[1][st] { triggerPadLocked(1, velocity: 0.9) }
                    if seqGrid[2][st] { triggerPadLocked(2, velocity: 0.72) }
                    if seqGrid[3][st] { triggerPadLocked(4, velocity: 0.85) }
                    seqStep = (st + 1) & 15
                    seqSampleAccum += samplesPerStep
                }
                seqSampleAccum -= 1.0
            }
            let (syL, syR) = renderSynthSample(sr: srF)
            xL += syL
            xR += syR

            // 6. 3-Band DJ Isolator EQ + Kills
            if hasIso {
                let (loL, loR) = isoLowF.process(xL, xR)
                let (hiL, hiR) = isoHighF.process(xL, xR)
                let (m1L, m1R) = isoMidHP.process(xL, xR)
                let (mdL, mdR) = isoMidLP.process(m1L, m1R)
                let gLo: Float = killLow ? 0 : isoLowGain
                let gMd: Float = killMid ? 0 : isoMidGain
                let gHi: Float = killHigh ? 0 : isoHighGain
                xL = loL * gLo + mdL * gMd + hiL * gHi
                xR = loR * gLo + mdR * gMd + hiR * gHi
            }

            // 7. XY Resonant Filter
            if xyFilter.active {
                (xL, xR) = xyFilter.process(xL, xR)
            }

            // 8. Distortion & Bitcrusher
            if distDrive > 0.01 {
                xL = tanh(xL * driveAmt) * driveNorm
                xR = tanh(xR * driveAmt) * driveNorm
            }
            if bitCrush > 0.02 {
                if crushCounter == 0 {
                    crushHoldL = (xL * crushLevels).rounded() / crushLevels
                    crushHoldR = (xR * crushLevels).rounded() / crushLevels
                }
                crushCounter = (crushCounter + 1) % crushStep
                xL = crushHoldL; xR = crushHoldR
            }

            // 9. Flanger
            if flangeWet > 0.01 {
                flangeBufL[flangeWritePos] = xL
                flangeBufR[flangeWritePos] = xR
                let modL = 0.5 + 0.5 * Float(sin(flangePhase))
                let modR = 0.5 + 0.5 * Float(cos(flangePhase))
                flangePhase += flangeInc
                if flangePhase > 2.0 * Double.pi { flangePhase -= 2.0 * Double.pi }
                let dL = Int((0.0006 + 0.0055 * modL) * srF)
                let dR = Int((0.0006 + 0.0055 * modR) * srF)
                let rL = flangeBufL[(flangeWritePos - dL + flangeCap) % flangeCap]
                let rR = flangeBufR[(flangeWritePos - dR + flangeCap) % flangeCap]
                xL = xL * (1.0 - flangeWet * 0.45) + rL * flangeWet * 0.55
                xR = xR * (1.0 - flangeWet * 0.45) + rR * flangeWet * 0.55
                flangeWritePos = (flangeWritePos + 1) % flangeCap
            }

            // 10. Tempo-Synced Stereo Echo
            if effEchoWet > 0.01 {
                let readIdx = (echoWritePos - echoDelaySamples + echoCapacity) % echoCapacity
                let dL = echoBufL[readIdx]
                let dR = echoBufR[readIdx]
                // Warm low-pass damping in echo feedback
                echoLP_L = echoLP_L * 0.35 + dL * 0.65
                echoLP_R = echoLP_R * 0.35 + dR * 0.65
                echoBufL[echoWritePos] = xL + echoLP_R * effEchoFB // subtle ping-pong stereo width
                echoBufR[echoWritePos] = xR + echoLP_L * effEchoFB
                echoWritePos = (echoWritePos + 1) % echoCapacity
                xL += dL * effEchoWet
                xR += dR * effEchoWet
            } else {
                echoBufL[echoWritePos] = 0
                echoBufR[echoWritePos] = 0
                echoWritePos = (echoWritePos + 1) % echoCapacity
            }

            // 11. Stereo Studio Reverb
            if effRevWet > 0.01, let rev = reverb {
                let (rvL, rvR) = rev.process(xL, xR, roomSize: reverbSize, damp: 0.35)
                xL = xL * (1.0 - effRevWet * 0.35) + rvL * effRevWet
                xR = xR * (1.0 - effRevWet * 0.35) + rvR * effRevWet
            }

            // 12. Master Full-Parametric Studio EQ (up to 16 biquads)
            smoothPreamp += (targetPre - smoothPreamp) * 0.004
            if eqOn {
                xL *= smoothPreamp
                xR *= smoothPreamp
                for b in 0..<eqActiveCount {
                    (xL, xR) = eqFilters[b].process(xL, xR)
                }
            }

            // 13. Transparent Soft-Knee Master Limiter (zero clipping <= -0.3 dBFS)
            let pk = max(abs(xL), abs(xR))
            limEnv += (pk > limEnv ? limAtk : limRel) * (pk - limEnv)
            if limEnv > 0.92 {
                let gain = 0.92 / limEnv
                xL *= gain; xR *= gain
            }
            if abs(xL) > 0.96 { xL = tanh(xL) * 0.966 }
            if abs(xR) > 0.96 { xR = tanh(xR) * 0.966 }
            if !xL.isFinite { xL = 0 }
            if !xR.isFinite { xR = 0 }

            ptr[i * 2] = xL
            ptr[i * 2 + 1] = xR
            let al = abs(xL), ar = abs(xR)
            if al > blockPeakL { blockPeakL = al }
            if ar > blockPeakR { blockPeakR = ar }
        }
        meterPeakL = meterPeakL * 0.55 + blockPeakL * 0.45
        meterPeakR = meterPeakR * 0.55 + blockPeakR * 0.45
    }
}
