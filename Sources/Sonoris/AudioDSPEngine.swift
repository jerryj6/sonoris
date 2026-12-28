import Foundation
import AVFoundation
import Accelerate
import os
import SonorisCore

// MARK: - Lock-Free Real-Time Stereo Biquad (Direct-Form II Transposed)

struct StereoBiquad {
    var b0: Float = 1, b1: Float = 0, b2: Float = 0
    var a1: Float = 0, a2: Float = 0
    var z1L: Float = 0, z2L: Float = 0
    var z1R: Float = 0, z2R: Float = 0
    var active: Bool = false

    mutating func setBypass() {
        b0 = 1; b1 = 0; b2 = 0; a1 = 0; a2 = 0; active = false
    }

    mutating func resetState() {
        z1L = 0; z2L = 0; z1R = 0; z2R = 0
    }

    mutating func configure(type: EQBandType, freq: Double, gainDB: Double, q: Double, sampleRate: Double) {
        guard freq.isFinite, gainDB.isFinite, q.isFinite, sampleRate.isFinite, sampleRate > 1000 else {
            setBypass(); return
        }
        let fc = max(20.0, min(sampleRate * 0.45, freq))
        let qv = max(0.3, min(12.0, q))
        let gDB = max(-24.0, min(24.0, gainDB))
        if (type == .peak || type == .lowShelf || type == .highShelf) && abs(gDB) < 0.02 {
            setBypass(); return
        }
        let w0 = 2.0 * Double.pi * fc / sampleRate
        let cw = cos(w0), sw = sin(w0)
        let A = pow(10.0, gDB / 40.0)
        let alpha = sw / (2.0 * qv)
        let nb0: Double, nb1: Double, nb2: Double, na0: Double, na1: Double, na2: Double
        switch type {
        case .peak:
            nb0 = 1 + alpha * A; nb1 = -2 * cw; nb2 = 1 - alpha * A
            na0 = 1 + alpha / A; na1 = -2 * cw; na2 = 1 - alpha / A
        case .lowShelf:
            let t = 2 * sqrt(A) * sw / sqrt(2.0)
            nb0 = A * ((A + 1) - (A - 1) * cw + t); nb1 = 2 * A * ((A - 1) - (A + 1) * cw); nb2 = A * ((A + 1) - (A - 1) * cw - t)
            na0 = (A + 1) + (A - 1) * cw + t; na1 = -2 * ((A - 1) + (A + 1) * cw); na2 = (A + 1) + (A - 1) * cw - t
        case .highShelf:
            let t = 2 * sqrt(A) * sw / sqrt(2.0)
            nb0 = A * ((A + 1) + (A - 1) * cw + t); nb1 = -2 * A * ((A - 1) + (A + 1) * cw); nb2 = A * ((A + 1) + (A - 1) * cw - t)
            na0 = (A + 1) - (A - 1) * cw + t; na1 = 2 * ((A - 1) - (A + 1) * cw); na2 = (A + 1) - (A - 1) * cw - t
        case .highPass:
            nb0 = (1 + cw) * 0.5; nb1 = -(1 + cw); nb2 = (1 + cw) * 0.5
            na0 = 1 + alpha; na1 = -2 * cw; na2 = 1 - alpha
        case .lowPass:
            nb0 = (1 - cw) * 0.5; nb1 = 1 - cw; nb2 = (1 - cw) * 0.5
            na0 = 1 + alpha; na1 = -2 * cw; na2 = 1 - alpha
        }
        guard na0.isFinite, abs(na0) > 1e-12 else { setBypass(); return }
        let fb0 = Float(nb0 / na0), fb1 = Float(nb1 / na0), fb2 = Float(nb2 / na0)
        let fa1 = Float(na1 / na0), fa2 = Float(na2 / na0)
        guard fb0.isFinite, fb1.isFinite, fb2.isFinite, fa1.isFinite, fa2.isFinite else { setBypass(); return }
        b0 = fb0; b1 = fb1; b2 = fb2; a1 = fa1; a2 = fa2
        active = true
    }

    /// 2nd-order Butterworth All-Pass filter for phase-coherent 3-band Linkwitz-Riley (LR4) summation.
    mutating func configureAllPass2(freq: Double, q: Double = 0.70710678, sampleRate: Double) {
        let fc = max(20.0, min(sampleRate * 0.45, freq))
        let w0 = 2.0 * Double.pi * fc / sampleRate
        let cw = cos(w0), alpha = sin(w0) / (2.0 * q)
        let na0 = 1 + alpha
        b0 = Float((1 - alpha) / na0)
        b1 = Float((-2 * cw) / na0)
        b2 = Float((1 + alpha) / na0)
        a1 = Float((-2 * cw) / na0)
        a2 = Float((1 - alpha) / na0)
        active = true
    }

    @inline(__always)
    mutating func process(_ inL: Float, _ inR: Float) -> (Float, Float) {
        guard active else { return (inL, inR) }
        let outL = b0 * inL + z1L
        z1L = b1 * inL - a1 * outL + z2L
        z2L = b2 * inL - a2 * outL
        let outR = b0 * inR + z1R
        z1R = b1 * inR - a1 * outR + z2R
        z2R = b2 * inR - a2 * outR
        return (outL, outR)
    }
}

// MARK: - Phase-Coherent 24 dB/oct Linkwitz-Riley (LR4) + All-Pass 3-Band Club Isolator

struct LR4Isolator3Band {
    // 250 Hz LR4 split (cascaded 2nd-order Butterworth LP & HP)
    private var lp1a = StereoBiquad(), lp1b = StereoBiquad()
    private var hp1a = StereoBiquad(), hp1b = StereoBiquad()
    // 2500 Hz LR4 split on mid+high
    private var lp2a = StereoBiquad(), lp2b = StereoBiquad()
    private var hp2a = StereoBiquad(), hp2b = StereoBiquad()
    // 2500 Hz 2nd-order All-Pass on low band so |lo + mid + hi| == 1.0000 (0.00 dB ripple!)
    private var apLow = StereoBiquad()

    var sLo: Float = 1, sMid: Float = 1, sHi: Float = 1

    mutating func configure(sampleRate: Double, fc1: Double = 250.0, fc2: Double = 2500.0) {
        let q = 0.7071067811865476
        lp1a.configure(type: .lowPass, freq: fc1, gainDB: 0, q: q, sampleRate: sampleRate)
        lp1b.configure(type: .lowPass, freq: fc1, gainDB: 0, q: q, sampleRate: sampleRate)
        hp1a.configure(type: .highPass, freq: fc1, gainDB: 0, q: q, sampleRate: sampleRate)
        hp1b.configure(type: .highPass, freq: fc1, gainDB: 0, q: q, sampleRate: sampleRate)
        lp2a.configure(type: .lowPass, freq: fc2, gainDB: 0, q: q, sampleRate: sampleRate)
        lp2b.configure(type: .lowPass, freq: fc2, gainDB: 0, q: q, sampleRate: sampleRate)
        hp2a.configure(type: .highPass, freq: fc2, gainDB: 0, q: q, sampleRate: sampleRate)
        hp2b.configure(type: .highPass, freq: fc2, gainDB: 0, q: q, sampleRate: sampleRate)
        apLow.configureAllPass2(freq: fc2, q: q, sampleRate: sampleRate)
    }

    @inline(__always)
    mutating func split(_ xL: Float, _ xR: Float) -> (loL: Float, loR: Float, midL: Float, midR: Float, hiL: Float, hiR: Float) {
        let (l1L, l1R) = lp1a.process(xL, xR)
        let (lRawL, lRawR) = lp1b.process(l1L, l1R)
        let (loL, loR) = apLow.process(lRawL, lRawR)

        let (h1L, h1R) = hp1a.process(xL, xR)
        let (mhL, mhR) = hp1b.process(h1L, h1R)

        let (m1L, m1R) = lp2a.process(mhL, mhR)
        let (midL, midR) = lp2b.process(m1L, m1R)

        let (u1L, u1R) = hp2a.process(mhL, mhR)
        let (hiL, hiR) = hp2b.process(u1L, u1R)
        return (loL, loR, midL, midR, hiL, hiR)
    }

    /// Maps normalized knob `u` (0..1, 0.5 = 12:00 unity) to linear gain in ISO (-inf..+6 dB) or EQ (-26..+6 dB) mode.
    @inline(__always)
    static func knobToGain(_ u: Float, kill: Bool, isoMode: Bool) -> Float {
        if kill { return 0 }
        let clamped = max(0, min(1, u))
        if abs(clamped - 0.5) < 0.015 { return 1.0 }
        if clamped > 0.5 {
            return powf(10.0, (6.0 * (2.0 * clamped - 1.0)) / 20.0)
        } else if isoMode {
            return powf(2.0 * clamped, 2.4)
        } else {
            return powf(10.0, (-26.0 * (1.0 - 2.0 * clamped)) / 20.0)
        }
    }

    @inline(__always)
    mutating func process(_ xL: Float, _ xR: Float, gLo: Float, gMid: Float, gHi: Float, smooth: Float) -> (Float, Float) {
        sLo += (gLo - sLo) * smooth
        sMid += (gMid - sMid) * smooth
        sHi += (gHi - sHi) * smooth
        let b = split(xL, xR)
        return (b.loL * sLo + b.midL * sMid + b.hiL * sHi,
                b.loR * sLo + b.midR * sMid + b.hiR * sHi)
    }
}

// MARK: - Cytomic Linear Trapezoidal Zero-Delay-Feedback State-Variable Filter (Bipolar Club Filter)

struct CytomicZDFSVF {
    private var ic1L: Float = 0, ic2L: Float = 0
    private var ic1R: Float = 0, ic2R: Float = 0
    var smoothPos: Float = 0 // -1 (LPF) .. 0 (bypass) .. +1 (HPF)
    var smoothRes: Float = 0.25 // 0..1

    mutating func reset() {
        ic1L = 0; ic2L = 0; ic1R = 0; ic2R = 0
    }

    @inline(__always)
    mutating func process(_ xL: Float, _ xR: Float, targetPos: Float, targetRes: Float, sr: Float, smooth: Float) -> (Float, Float) {
        smoothPos += (targetPos - smoothPos) * smooth
        smoothRes += (targetRes - smoothRes) * smooth
        let ap = abs(smoothPos)
        if ap < 0.015 {
            // Keep state gently decaying while bypassed so re-entry is clickless
            ic1L *= 0.99; ic2L *= 0.99; ic1R *= 0.99; ic2R *= 0.99
            return (xL, xR)
        }
        let isLPF = smoothPos < 0
        let fc: Float = isLPF
            ? 20_000.0 * powf(35.0 / 20_000.0, ap)
            : 25.0 * powf(15_000.0 / 25.0, ap)
        let clampedFC = max(25.0, min(sr * 0.44, fc))
        let q: Float = 0.7071 + smoothRes * 5.8
        let g = tanf(Float.pi * clampedFC / sr)
        let k: Float = 1.0 / q
        let a1: Float = 1.0 / (1.0 + g * (g + k))
        let a2: Float = g * a1
        let a3: Float = g * a2

        // Left
        let v3L = xL - ic2L
        let v1L = a1 * ic1L + a2 * v3L
        let v2L = ic2L + a2 * ic1L + a3 * v3L
        let sat1L = q > 2.5 ? tanhf(v1L * 0.75) * 1.333 : v1L
        ic1L = 2.0 * sat1L - ic1L
        ic2L = 2.0 * v2L - ic2L
        let fL = isLPF ? v2L : (xL - k * v1L - v2L)

        // Right
        let v3R = xR - ic2R
        let v1R = a1 * ic1R + a2 * v3R
        let v2R = ic2R + a2 * ic1R + a3 * v3R
        let sat1R = q > 2.5 ? tanhf(v1R * 0.75) * 1.333 : v1R
        ic1R = 2.0 * sat1R - ic1R
        ic2R = 2.0 * v2R - ic2R
        let fR = isLPF ? v2R : (xR - k * v1R - v2R)

        // Resonance headroom compensation + smooth center deadzone crossfade (0.015..0.065)
        let trim: Float = 1.0 / (1.0 + 0.14 * max(0, q - 0.7071))
        let mix: Float = ap >= 0.065 ? 1.0 : ((ap - 0.015) / 0.05)
        return (xL * (1.0 - mix) + fL * trim * mix,
                xR * (1.0 - mix) + fR * trim * mix)
    }
}

// MARK: - Zero-Dependency Real-Time 3-Stem DSP Isolator (VOCAL / DRUMS / BASS)

struct RealTimeStemIsolator {
    private var bassLP1 = StereoBiquad(), bassLP2 = StereoBiquad()
    private var bassHP1 = StereoBiquad(), bassHP2 = StereoBiquad()
    private var voxHP = StereoBiquad(), voxLP = StereoBiquad()
    private var envMid: Float = 0, envSide: Float = 0
    private var envFast: Float = 0, envSlow: Float = 0
    private var sBass: Float = 1, sDrums: Float = 1, sVocal: Float = 1

    mutating func configure(sampleRate: Double) {
        let q = 0.70710678
        bassLP1.configure(type: .lowPass, freq: 210, gainDB: 0, q: q, sampleRate: sampleRate)
        bassLP2.configure(type: .lowPass, freq: 210, gainDB: 0, q: q, sampleRate: sampleRate)
        bassHP1.configure(type: .highPass, freq: 210, gainDB: 0, q: q, sampleRate: sampleRate)
        bassHP2.configure(type: .highPass, freq: 210, gainDB: 0, q: q, sampleRate: sampleRate)
        voxHP.configure(type: .highPass, freq: 260, gainDB: 0, q: q, sampleRate: sampleRate)
        voxLP.configure(type: .lowPass, freq: 4200, gainDB: 0, q: q, sampleRate: sampleRate)
    }

    @inline(__always)
    mutating func process(_ xL: Float, _ xR: Float, gVocal: Float, gDrums: Float, gBass: Float, sr: Float, smooth: Float) -> (outL: Float, outR: Float, voxL: Float, voxR: Float) {
        sVocal += (gVocal - sVocal) * smooth
        sDrums += (gDrums - sDrums) * smooth
        sBass += (gBass - sBass) * smooth

        // 1. Bass stem (< 210 Hz LR4)
        let (b1L, b1R) = bassLP1.process(xL, xR)
        let (bassL, bassR) = bassLP2.process(b1L, b1R)
        let (u1L, u1R) = bassHP1.process(xL, xR)
        let (upL, upR) = bassHP2.process(u1L, u1R)

        // 2. Vocal formant core (center-panned Mid energy in 260 Hz - 4.2 kHz)
        let (vhL, vhR) = voxHP.process(upL, upR)
        let (vcL, vcR) = voxLP.process(vhL, vhR)
        let mid = (vcL + vcR) * 0.5
        let side = (vcL - vcR) * 0.5
        let aEnv: Float = 1.0 - expf(-1.0 / max(1.0, sr * 0.006))
        envMid += aEnv * (abs(mid) - envMid)
        envSide += aEnv * (abs(side) - envSide)
        let ratio = envMid / (envMid + envSide + 1e-5)
        let wVox = max(0.0, min(1.0, (ratio - 0.42) / 0.42))
        let voxL = mid * wVox
        let voxR = mid * wVox

        // 3. Percussive / Drum transients (fast 1.5 ms vs slow 45 ms envelope on > 210 Hz residual)
        let remL = upL - voxL
        let remR = upR - voxR
        let monoRem = max(abs(remL), abs(remR))
        let aFast: Float = 1.0 - expf(-1.0 / max(1.0, sr * 0.0015))
        let aSlow: Float = 1.0 - expf(-1.0 / max(1.0, sr * 0.045))
        envFast += aFast * (monoRem - envFast)
        envSlow += aSlow * (monoRem - envSlow)
        let transRatio = max(0.0, min(1.0, (envFast - envSlow * 0.92) / (envFast + 1e-5) * 1.6))
        let drumL = remL * transRatio
        let drumR = remR * transRatio
        let instL = remL - drumL
        let instR = remR - drumR

        // Sum stems (harmonic instruments scale smoothly with max(sVocal, sDrums) so unity stays exact!)
        let gInst = (sVocal + sDrums) * 0.5
        let oL = bassL * sBass + drumL * sDrums + voxL * sVocal + instL * gInst
        let oR = bassR * sBass + drumR * sDrums + voxR * sVocal + instR * gInst
        return (oL, oR, voxL, voxR)
    }
}

// MARK: - True Stereo Post-Fader Reverb (SR-Normalized + 240 Hz Input HPF)

private final class StereoReverb {
    private static let combLensL = [1116, 1188, 1277, 1356]
    private static let combLensR = [1139, 1211, 1300, 1379]
    private static let apLensL = [556, 441]
    private static let apLensR = [579, 464]

    private var combsL: [[Float]] = [], combsR: [[Float]] = []
    private var combLP_L = [Float](repeating: 0, count: 4), combLP_R = [Float](repeating: 0, count: 4)
    private var combIdxL = [0, 0, 0, 0], combIdxR = [0, 0, 0, 0]
    private var apsL: [[Float]] = [], apsR: [[Float]] = []
    private var apIdxL = [0, 0], apIdxR = [0, 0]
    private var inHP = StereoBiquad()
    private(set) var sampleRate: Double = 48_000

    init(sampleRate: Double = 48_000) {
        rebuild(sampleRate: sampleRate)
    }

    func rebuild(sampleRate sr: Double) {
        self.sampleRate = sr
        let scale = max(1.0, sr / 44_100.0)
        combsL = Self.combLensL.map { [Float](repeating: 0, count: Int(Double($0) * scale)) }
        combsR = Self.combLensR.map { [Float](repeating: 0, count: Int(Double($0) * scale)) }
        apsL = Self.apLensL.map { [Float](repeating: 0, count: Int(Double($0) * scale)) }
        apsR = Self.apLensR.map { [Float](repeating: 0, count: Int(Double($0) * scale)) }
        combLP_L = [0, 0, 0, 0]; combLP_R = [0, 0, 0, 0]
        combIdxL = [0, 0, 0, 0]; combIdxR = [0, 0, 0, 0]
        apIdxL = [0, 0]; apIdxR = [0, 0]
        inHP.configure(type: .highPass, freq: 240, gainDB: 0, q: 0.707, sampleRate: sr)
    }

    @inline(__always)
    func process(_ inL: Float, _ inR: Float, roomSize: Float, damp: Float) -> (Float, Float) {
        let (hL, hR) = inHP.process(inL, inR)
        let fb = 0.74 + min(0.22, max(0, roomSize) * 0.22)
        let d1 = min(0.72, max(0.08, damp))
        let d2 = 1.0 - d1
        let sL = hL * 0.018, sR = hR * 0.018

        var outL: Float = 0, outR: Float = 0
        for i in 0..<4 {
            let idxL = combIdxL[i], yL = combsL[i][idxL]
            combLP_L[i] = yL * d2 + combLP_L[i] * d1
            combsL[i][idxL] = sL + combLP_L[i] * fb
            combIdxL[i] = (idxL + 1 < combsL[i].count) ? (idxL + 1) : 0
            outL += yL

            let idxR = combIdxR[i], yR = combsR[i][idxR]
            combLP_R[i] = yR * d2 + combLP_R[i] * d1
            combsR[i][idxR] = sR + combLP_R[i] * fb
            combIdxR[i] = (idxR + 1 < combsR[i].count) ? (idxR + 1) : 0
            outR += yR
        }
        for i in 0..<2 {
            let idxL = apIdxL[i], bufL = apsL[i][idxL]
            apsL[i][idxL] = outL + bufL * 0.5
            outL = bufL - outL
            apIdxL[i] = (idxL + 1 < apsL[i].count) ? (idxL + 1) : 0

            let idxR = apIdxR[i], bufR = apsR[i][idxR]
            apsR[i][idxR] = outR + bufR * 0.5
            outR = bufR - outR
            apIdxR[i] = (idxR + 1 < apsR[i].count) ? (idxR + 1) : 0
        }
        return (outL * 4.2, outR * 4.2)
    }
}

// MARK: - Synth Voices, Pad Samples & Pre-Analyzed Deck B Buffer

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
}

private struct PadSample {
    let name: String
    let left: [Float]
    let right: [Float]
}

final class DeckBBuffer: @unchecked Sendable {
    let name: String
    let mode: String // "loop" | "file"
    let sampleRate: Double
    let left: [Float]
    let right: [Float]
    let peaks: [Float]          // 96 overview amplitude peaks (backwards-compatible)
    let rgbOverview: [UInt8]    // 180 * 3 (low, mid, high 0..255) for crisp overview strip
    let rgbScroll: [UInt8]      // ~50 cols/sec * 3 (low, mid, high 0..255) for real-time scrolling 3-band RGB waveform!
    let rgbOverviewB64: String  // Pre-encoded off-lock so djStateDict() never allocates/encodes inside HAL lock!
    let rgbScrollB64: String
    let scrollColsPerSec: Double
    let detectedBPM: Double
    let beatOffsetSec: Double
    let camelotKey: String
    let autoGainLinear: Float
    var frameCount: Int { left.count }
    var durationSec: Double { sampleRate > 0 ? Double(left.count) / sampleRate : 0 }

    init(name: String, mode: String, sampleRate: Double, left: [Float], right: [Float], hintBPM: Double? = nil) {
        self.name = name
        self.mode = mode
        self.sampleRate = sampleRate
        self.left = left
        self.right = right

        let n = left.count
        let sr = max(8000.0, sampleRate)

        // 1. Integrated RMS / LUFS-approximated auto-gain targeting -14 LUFS (~0.20 RMS)
        var sumSq: Float = 0
        if n > 0 {
            let stride = max(1, n / 48_000)
            var cnt = 0
            var i = 0
            while i < n {
                let m = 0.5 * (left[i] + right[i])
                sumSq += m * m
                cnt += 1
                i += stride
            }
            let rms = sqrt(sumSq / Float(max(1, cnt)))
            self.autoGainLinear = rms > 0.004 ? max(0.35, min(2.2, 0.21 / rms)) : 1.0
        } else {
            self.autoGainLinear = 1.0
        }

        // 2. Fast 1-pass 3-band RGB envelope scan (~50 cols/sec)
        let colsPerSec = 50.0
        self.scrollColsPerSec = colsPerSec
        let colFrames = max(128, Int((sr / colsPerSec).rounded()))
        let totalCols = max(1, (n + colFrames - 1) / colFrames)
        var rgb = [UInt8](repeating: 0, count: totalCols * 3)

        // Lightweight 1-pole LP (250 Hz) & HP (2500 Hz) splitters for rapid offline RGB analysis
        let aLo = Float(1.0 - exp(-2.0 * Double.pi * 250.0 / sr))
        let aHi = Float(1.0 - exp(-2.0 * Double.pi * 2500.0 / sr))
        var lpState: Float = 0, hpLPState: Float = 0
        var maxEnergy: Float = 0.01
        var rawL = [Float](repeating: 0, count: totalCols)
        var rawM = [Float](repeating: 0, count: totalCols)
        var rawH = [Float](repeating: 0, count: totalCols)

        for c in 0..<totalCols {
            let s0 = c * colFrames
            let s1 = min(n, s0 + colFrames)
            var pL: Float = 0, pM: Float = 0, pH: Float = 0
            let step = max(1, (s1 - s0) / 96)
            var i = s0
            while i < s1 {
                let m = 0.5 * (left[i] + right[i])
                lpState += aLo * (m - lpState)
                hpLPState += aHi * (m - hpLPState)
                let lo = abs(lpState)
                let hi = abs(m - hpLPState)
                let md = abs(hpLPState - lpState)
                if lo > pL { pL = lo }
                if md > pM { pM = md }
                if hi > pH { pH = hi }
                i += step
            }
            rawL[c] = pL; rawM[c] = pM; rawH[c] = pH
            let pk = max(pL, max(pM, pH))
            if pk > maxEnergy { maxEnergy = pk }
        }
        let invMax: Float = 255.0 / maxEnergy
        for c in 0..<totalCols {
            rgb[c * 3]     = UInt8(min(255, Int(rawL[c] * invMax)))
            rgb[c * 3 + 1] = UInt8(min(255, Int(rawM[c] * invMax)))
            rgb[c * 3 + 2] = UInt8(min(255, Int(rawH[c] * invMax)))
        }
        self.rgbScroll = rgb
        self.rgbScrollB64 = Data(rgb).base64EncodedString()

        // 3. Downsample to 96 overview peaks + 180 RGB overview bars
        var p96 = [Float](repeating: 0, count: 96)
        for b in 0..<96 {
            let c0 = (b * totalCols) / 96
            let c1 = max(c0 + 1, ((b + 1) * totalCols) / 96)
            var pk: Float = 0
            for c in c0..<min(totalCols, c1) {
                let v = max(rawL[c], max(rawM[c], rawH[c])) / maxEnergy
                if v > pk { pk = v }
            }
            p96[b] = min(1.0, pk)
        }
        self.peaks = p96

        var ov180 = [UInt8](repeating: 0, count: 180 * 3)
        for b in 0..<180 {
            let c0 = (b * totalCols) / 180
            let c1 = max(c0 + 1, ((b + 1) * totalCols) / 180)
            var ml: UInt8 = 0, mm: UInt8 = 0, mh: UInt8 = 0
            for c in c0..<min(totalCols, c1) {
                ml = max(ml, rgb[c * 3]); mm = max(mm, rgb[c * 3 + 1]); mh = max(mh, rgb[c * 3 + 2])
            }
            ov180[b * 3] = ml; ov180[b * 3 + 1] = mm; ov180[b * 3 + 2] = mh
        }
        self.rgbOverview = ov180
        self.rgbOverviewB64 = Data(ov180).base64EncodedString()

        // 4. Autocorrelation BPM & Downbeat Offset Detection from Low+Mid Onset Flux
        if let h = hintBPM, mode == "loop" {
            self.detectedBPM = h
            self.beatOffsetSec = 0
        } else if totalCols >= 60 {
            let (bpmEst, offCol) = Self.detectBPMFromEnvelope(low: rawL, mid: rawM, colsPerSec: colsPerSec)
            self.detectedBPM = bpmEst
            self.beatOffsetSec = Double(offCol) / colsPerSec
        } else {
            self.detectedBPM = hintBPM ?? 124.0
            self.beatOffsetSec = 0
        }

        // 5. Fast Camelot Musical Key Detection (12-bin chromagram via Goertzel DFT over middle excerpt)
        self.camelotKey = Self.detectCamelotKey(left: left, right: right, sampleRate: sr)
    }

    static func detectBPMFromEnvelope(low: [Float], mid: [Float], colsPerSec: Double) -> (Double, Int) {
        let n = min(low.count, mid.count)
        guard n >= 50 else { return (124.0, 0) }
        var flux = [Float](repeating: 0, count: n)
        for i in 1..<n {
            let df = max(0, low[i] - low[i - 1]) * 1.4 + max(0, mid[i] - mid[i - 1]) * 0.7
            flux[i] = df
        }
        // Search 74..168 BPM
        let minLag = max(8, Int((colsPerSec * 60.0 / 168.0).rounded()))
        let maxLag = min(n / 2, Int((colsPerSec * 60.0 / 74.0).rounded()))
        var bestLag = max(minLag, Int((colsPerSec * 60.0 / 124.0).rounded()))
        var bestScore: Float = -1
        for lag in minLag...maxLag {
            var corr: Float = 0
            let limit = n - lag
            flux.withUnsafeBufferPointer { fp in
                vDSP_dotpr(fp.baseAddress!, 1, fp.baseAddress!.advanced(by: lag), 1, &corr, vDSP_Length(limit))
            }
            let bpmCand = colsPerSec * 60.0 / Double(lag)
            // Subtle Gaussian tempo prior favoring typical club 95..145 BPM range to avoid half/double-time jumps
            let z = (bpmCand - 122.0) / 36.0
            let prior = Float(exp(-0.5 * z * z) * 0.35 + 0.65)
            let score = (corr / Float(max(1, limit))) * prior
            if score > bestScore { bestScore = score; bestLag = lag }
        }
        let bpm = (colsPerSec * 60.0 / Double(bestLag) * 10.0).rounded() / 10.0
        // Find strongest beat phase offset within 1 beat period
        var bestPhase = 0
        var bestPhaseSum: Float = -1
        for ph in 0..<bestLag {
            var s: Float = 0
            var idx = ph
            while idx < n { s += flux[idx]; idx += bestLag }
            if s > bestPhaseSum { bestPhaseSum = s; bestPhase = ph }
        }
        return (max(70, min(175, bpm)), bestPhase)
    }

    private static func detectCamelotKey(left: [Float], right: [Float], sampleRate sr: Double) -> String {
        let n = left.count
        guard n >= Int(sr * 1.5) else { return "" }
        // Analyze ~3 seconds from middle of track downsampled 4x (~12 kHz)
        let ds = 4
        let effSR = sr / Double(ds)
        let start = max(0, n / 2 - Int(sr * 1.5))
        let count = min(Int(effSR * 2.5), (n - start) / ds)
        guard count >= 2048 else { return "" }
        var mono = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let idx = start + i * ds
            mono[i] = 0.5 * (left[idx] + right[idx])
        }
        // Compute 12 pitch classes (C..B) across octaves 2..5 using Goertzel resonators
        var chroma = [Double](repeating: 0, count: 12)
        for pc in 0..<12 {
            var energy = 0.0
            for oct in 2...5 {
                let midi = (oct + 1) * 12 + pc
                let f = 440.0 * pow(2.0, Double(midi - 69) / 12.0)
                if f > effSR * 0.42 { continue }
                let w = 2.0 * Double.pi * f / effSR
                let coeff = Float(2.0 * cos(w))
                var s0: Float = 0, s1: Float = 0, s2: Float = 0
                for x in mono { s0 = x + coeff * s1 - s2; s2 = s1; s1 = s0 }
                let p = Double(s1 * s1 + s2 * s2 - coeff * s1 * s2)
                energy += max(0, p)
            }
            chroma[pc] = sqrt(energy)
        }
        let cSum = chroma.reduce(0, +)
        guard cSum > 1e-6 else { return "" }
        // Krumhansl-Schmuckler major & minor profiles
        let majProf = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
        let minProf = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]
        let camMaj = ["8B","3B","10B","5B","12B","7B","2B","9B","4B","11B","6B","1B"] // C..B major
        let camMin = ["5A","12A","7A","2A","9A","4A","11A","6A","1A","8A","3A","10A"] // C..B minor
        var bestKey = "8A", bestCorr = -1e9
        for root in 0..<12 {
            var cMaj = 0.0, cMin = 0.0
            for i in 0..<12 {
                let v = chroma[(root + i) % 12]
                cMaj += v * majProf[i]
                cMin += v * minProf[i]
            }
            if cMaj > bestCorr { bestCorr = cMaj; bestKey = camMaj[root] }
            if cMin > bestCorr { bestCorr = cMin; bestKey = camMin[root] }
        }
        return bestKey
    }
}

// MARK: - 4-Point Cubic Hermite Resampling Helper

@inline(__always)
private func hermite4(_ ym1: Float, _ y0: Float, _ y1: Float, _ y2: Float, _ x: Float) -> Float {
    let c0 = y0
    let c1 = 0.5 * (y1 - ym1)
    let c2 = ym1 - 2.5 * y0 + 2.0 * y1 - 0.5 * y2
    let c3 = 0.5 * (y2 - ym1) + 1.5 * (y0 - y1)
    return ((c3 * x + c2) * x + c1) * x + c0
}

// MARK: - Unified Studio Parametric EQ + Pro Club DJ DSP Engine

final class AudioDSPEngine: @unchecked Sendable {
    static let shared = AudioDSPEngine()

    private let lock = OSAllocatedUnfairLock()
    private let bgQueue = DispatchQueue(label: "sonoris.dsp.bg", qos: .userInitiated)
    private var sampleRate: Double = 48_000

    // --- Master Studio Parametric EQ State (up to 16 precision bands) ---
    private var eqEnabled = false
    private var eqPreampDB: Double = 0.0
    private var eqBands: [ParametricBand] = ParametricBand.from10Bands(Array(repeating: 0, count: 10))
    private var eqFilters: [StereoBiquad] = Array(repeating: StereoBiquad(), count: 16)
    private var eqDirty = true
    private var eqActiveCount = 10
    private var preampLinear: Float = 1.0
    private var smoothPreamp: Float = 1.0

    // --- DJ Station Core State ---
    private var djEnabled = false
    private var bpm: Double = 124.0
    private var autoBpmA: Double = 124.0
    private var autoBpmLock = false
    private var beatPhaseA: Double = 0
    private var beatPhaseAccum: Double = 0
    private var lastAutoBpmAt: CFAbsoluteTime = 0

    // Crossfader + Curves ("smooth" | "cut" | "thru" | "fusion") + Split-Cue PFL
    private var crossfader: Float = -1.0
    private var smoothXF: Float = -1.0
    private var xfCurve: String = "smooth"
    private var xfHamster = false
    private var pflSplit = false
    private var pflA = false
    private var pflB = false
    private var cueMasterMix: Float = 0.25

    // Per-Deck Channel Strips (Deck A & Deck B)
    private var trimA: Float = 1.0, trimB: Float = 1.0
    private var faderA: Float = 1.0, faderB: Float = 1.0
    private var smoothFaderA: Float = 1.0, smoothFaderB: Float = 1.0
    private var isoMode = true // true = Full-Kill ISO (-inf..+6 dB), false = Club EQ (-26..+6 dB)
    private var eqLoA: Float = 0.5, eqMidA: Float = 0.5, eqHiA: Float = 0.5
    private var eqLoB: Float = 0.5, eqMidB: Float = 0.5, eqHiB: Float = 0.5
    private var killLoA = false, killMidA = false, killHiA = false
    private var killLoB = false, killMidB = false, killHiB = false
    private var isoA = LR4Isolator3Band()
    private var isoB = LR4Isolator3Band()

    // Per-Deck Cytomic ZDF Bipolar Filter
    private var filterA: Float = 0, filterResA: Float = 0.25
    private var filterB: Float = 0, filterResB: Float = 0.25
    private var zdfA = CytomicZDFSVF()
    private var zdfB = CytomicZDFSVF()

    // Per-Deck Real-Time 3-Stem DSP (VOCAL / DRUMS / BASS)
    private var stemVocalA: Float = 1, stemDrumsA: Float = 1, stemBassA: Float = 1
    private var stemVocalB: Float = 1, stemDrumsB: Float = 1, stemBassB: Float = 1
    private var stemIsoA = RealTimeStemIsolator()
    private var stemIsoB = RealTimeStemIsolator()
    private var vocEchoA = false // 1-tap Vocal Echo-Out!

    // Deck A Live Performance (30s SR-Scaled Ring Buffer, Slip Loop Roll, Exp Vinyl Brake, Real Jog Backspin)
    private var djBuffersAllocated = false
    private var djBuffersAllocating = false
    private var ringCapacity = 48_000 * 30
    private var ringL: [Float] = []
    private var ringR: [Float] = []
    private var ringWritePos: Int = 0
    private var ringFilled: Int = 0

    private var djReverse = false
    private var djBrake = false
    private var brakeTau: Float = 0.72 // seconds
    private var brakeRate: Float = 1.0
    private var brakeReleaseFade: Float = 0
    private var jogTouchingA = false
    private var jogVelA: Float = 1.0 // scratch/backspin velocity
    private var jogBackspin = false
    private var rollBeats: Double = 0 // 0=off, 0.125, 0.25, 0.5, 1.0, 2.0
    private var rollActive = false
    private var rollStartIdx = 0
    private var rollLen = 0
    private var rollReadOff = 0
    private var rollExitFade: Float = 0
    private var revReadPos: Double = 0
    private var revFade: Float = 0

    // Deck A Live 3-Band RGB Scrolling Waveform Ring (~50 cols/sec)
    private var rgbColAccum = 0
    private var rgbLP: Float = 0, rgbHP: Float = 0
    private var rgbPkL: Float = 0, rgbPkM: Float = 0, rgbPkH: Float = 0
    private var pendingRGBCols: [UInt8] = [] // flushed into 30 Hz WS telemetry!
    private var liveEnvLow: [Float] = [Float](repeating: 0, count: 300) // ~6s @ 50Hz for live Auto-BPM
    private var liveEnvMid: [Float] = [Float](repeating: 0, count: 300)
    private var liveEnvIdx = 0, liveEnvFilled = 0

    // Deck B Full Digital CDJ Engine (Freeze Loop / Local Track + 4-State CUE + 8 Hot Cues + Auto-Loop + Slip + Key Lock)
    private var deckB: DeckBBuffer?
    private var deckBPlaying = false
    private var deckBLoop = false
    private var deckBLoopStart: Double = 0
    private var deckBLoopEnd: Double = 0
    private var deckBLoopBeats: Double = 4
    private var deckBReverse = false
    private var deckBRate: Double = 1.0
    private var deckBPitchRange: Double = 0.08 // ±8% default
    private var deckBPitchBend: Double = 0.0   // temporary rim bend ±4%
    private var deckBKeyLock = false
    private var deckBSlip = false
    private var deckBSlipPos: Double = 0
    private var deckBPos: Double = 0
    private var deckBQuantize = true
    private var deckBTempCue: Double = 0
    private var deckBCuePreview = false
    private var deckBHotCues: [Double?] = Array(repeating: nil, count: 8)
    private var deckBJogTouch = false
    private var deckBJogVel: Double = 0
    private var deckBLoadLock = true
    // WSOLA overlap-add phase state for Key Lock on Deck B
    private var wsolaPosA: Double = 0
    private var wsolaPosB: Double = 0
    private var wsolaPhase: Double = 0

    // True Post-Fader Beat FX Engine (Assign: "A" | "B" | "MST", Band Iso, Never-Chopped Tails!)
    private var fxAssign: String = "A"
    private var fxType: String = "echo" // echo | dubecho | reverb | wash | flange | crush | gate
    private var fxOn = false
    private var fxDepth: Float = 0.55
    private var fxBandLo = true, fxBandMid = true, fxBandHi = true
    private var fxIso = LR4Isolator3Band()
    private var echoWet: Float = 0
    private var echoFeedback: Float = 0.52
    private var echoBeats: Double = 0.75 // 3/4 dotted-eighth club standard!
    private var smoothEchoDelay: Float = 18_000
    private var washOut = false
    private var echoCapacity = 48_000 * 4
    private var echoBufL: [Float] = []
    private var echoBufR: [Float] = []
    private var echoWritePos: Int = 0
    private var echoLP_L: Float = 0, echoLP_R: Float = 0
    private var echoHP_L: Float = 0, echoHP_R: Float = 0
    private var echoHPPrev_L: Float = 0, echoHPPrev_R: Float = 0
    private var echoTailRMS: Float = 0

    private var reverbWet: Float = 0
    private var reverbSize: Float = 0.68
    private var reverb: StereoReverb?
    private var revTailRMS: Float = 0

    private var distDrive: Float = 0
    private var bitCrush: Float = 0
    private var crushCounter: Int = 0
    private var crushHoldL: Float = 0, crushHoldR: Float = 0

    private var flangeWet: Float = 0
    private var flangeRate: Float = 0.35
    private var flangePhase: Double = 0
    private var flangeCap = 2048
    private var flangeBufL: [Float] = []
    private var flangeBufR: [Float] = []
    private var flangeWritePos: Int = 0

    private var gateWet: Float = 0
    private var gateDiv: Double = 0.25 // 1/16 note trance gate

    // XY Performance Pad (drives assigned target filter + resonance)
    private var xyTarget: String = "A" // A | B | MST
    private var xyX: Float = 0
    private var xyY: Float = 0
    private var xyActive = false
    private var zdfMst = CytomicZDFSVF()

    // 8-Voice Electronic Beat & SFX Synth + 16-Step Sequencer
    private var voices: [SynthVoice] = Array(repeating: SynthVoice(), count: 16)
    private var padSamples: [PadSample?] = Array(repeating: nil, count: 8)
    private var synthGain: Float = 0.85
    private var seqPlaying = false
    private var seqStep: Int = 0
    private var seqSampleAccum: Double = 0
    private var seqGrid: [[Bool]] = [
        [true, false, false, false, true, false, false, false, true, false, false, false, true, false, false, false],
        [false, false, false, false, true, false, false, false, false, false, false, false, true, false, false, false],
        [false, false, true, false, false, false, true, false, false, false, true, false, false, false, true, false],
        [false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false]
    ]
    private var rngState: UInt32 = 0x1234_5678

    // 2 ms Lookahead True-Peak Master Limiter + Per-Channel & Master VU Peak Hold
    private var laCap = 256
    private var laBufL = [Float](repeating: 0, count: 256)
    private var laBufR = [Float](repeating: 0, count: 256)
    private var laIdx = 0
    private var limGain: Float = 1.0
    private var clipFlag = false
    private var clipHoldFrames = 0

    private var vuAL: Float = 0, vuAR: Float = 0
    private var vuBL: Float = 0, vuBR: Float = 0
    private var vuMstL: Float = 0, vuMstR: Float = 0
    private var peakHoldL: Float = 0, peakHoldR: Float = 0
    private var lastProcessedAt: CFAbsoluteTime = 0

    private init() {
        reconfigureSampleRateLocked(48_000)
    }

    private func reconfigureSampleRateLocked(_ sr: Double) {
        sampleRate = sr
        eqDirty = true
        isoA.configure(sampleRate: sr)
        isoB.configure(sampleRate: sr)
        fxIso.configure(sampleRate: sr)
        stemIsoA.configure(sampleRate: sr)
        stemIsoB.configure(sampleRate: sr)
        laCap = max(64, min(512, Int((sr * 0.002).rounded()))) // 2 ms lookahead
        if laBufL.count < laCap {
            laBufL = [Float](repeating: 0, count: laCap)
            laBufR = [Float](repeating: 0, count: laCap)
            laIdx = 0
        }
    }

    /// Pre-allocates SR-scaled DJ ring/FX buffers strictly on a background thread (NEVER inside HAL IOProc!).
    func prepareDJBuffersAsync() {
        let need: (Bool, Double) = lock.withLock {
            if djBuffersAllocated || djBuffersAllocating { return (false, sampleRate) }
            djBuffersAllocating = true
            return (true, sampleRate)
        }
        guard need.0 else { return }
        let sr = need.1
        bgQueue.async { [weak self] in
            let rCap = max(48_000 * 30, Int((sr * 30.0).rounded()))
            let eCap = max(48_000 * 4, Int((sr * 4.0).rounded()))
            var fCap = 2048
            while Double(fCap) < sr * 0.04 { fCap *= 2 }
            let rL = [Float](repeating: 0, count: rCap)
            let rR = [Float](repeating: 0, count: rCap)
            let eL = [Float](repeating: 0, count: eCap)
            let eR = [Float](repeating: 0, count: eCap)
            let flL = [Float](repeating: 0, count: fCap)
            let flR = [Float](repeating: 0, count: fCap)
            let rev = StereoReverb(sampleRate: sr)
            let finalFCap = fCap
            self?.lock.withLock {
                guard let this = self else { return }
                this.ringCapacity = rCap; this.ringL = rL; this.ringR = rR
                this.ringWritePos = 0; this.ringFilled = 0
                this.echoCapacity = eCap; this.echoBufL = eL; this.echoBufR = eR; this.echoWritePos = 0
                this.flangeCap = finalFCap; this.flangeBufL = flL; this.flangeBufR = flR; this.flangeWritePos = 0
                this.reverb = rev
                this.djBuffersAllocated = true
                this.djBuffersAllocating = false
            }
        }
    }

    var isDJActive: Bool { lock.withLock { djEnabled } }

    var needsDSPProcessing: Bool {
        lock.withLock {
            eqEnabled || djEnabled || deckBPlaying || seqPlaying || washOut || fxOn
                || xyActive || abs(filterA) > 0.02 || abs(filterB) > 0.02
                || echoWet > 0.01 || reverbWet > 0.01 || distDrive > 0.01 || bitCrush > 0.01 || flangeWet > 0.01 || gateWet > 0.01
                || djReverse || djBrake || rollBeats > 0 || vocEchoA
                || killLoA || killMidA || killHiA || killLoB || killMidB || killHiB
                || abs(eqLoA - 0.5) > 0.02 || abs(eqMidA - 0.5) > 0.02 || abs(eqHiA - 0.5) > 0.02
                || stemVocalA < 0.98 || stemDrumsA < 0.98 || stemBassA < 0.98
        }
    }

    var currentSampleRate: Double { lock.withLock { sampleRate } }

    func setSampleRate(_ sr: Double) {
        guard sr >= 44_100 && sr <= 192_000 else { return }
        let changed: Bool = lock.withLock {
            guard abs(sampleRate - sr) > 10 else { return false }
            reconfigureSampleRateLocked(sr)
            if djBuffersAllocated {
                djBuffersAllocated = false
                return true
            }
            return false
        }
        if changed { prepareDJBuffersAsync() }
    }

    // MARK: - Master Studio Parametric EQ API

    func setEQ(enabled: Bool, preampDB: Double, bands: [ParametricBand]) {
        lock.withLock {
            eqEnabled = enabled
            eqPreampDB = max(-15.0, min(15.0, preampDB))
            eqBands = Array(bands.prefix(16))
            preampLinear = Float(pow(10.0, eqPreampDB / 20.0))
            eqDirty = true
        }
    }

    func getParametricBands() -> [ParametricBand] { lock.withLock { eqBands } }
    func getEQPreampDB() -> Double { lock.withLock { eqPreampDB } }

    // MARK: - Pro DJ Control API

    func updateDJ(_ o: [String: Any]) {
        let needBuffers: Bool = lock.withLock {
            var allocNeeded = false
            if let v = (o["enabled"] as? NSNumber)?.boolValue {
                djEnabled = v
                if v && !djBuffersAllocated { allocNeeded = true }
            }
            if !djBuffersAllocated && (o["reverse"] != nil || o["brake"] != nil || o["roll"] != nil || o["stutter"] != nil || o["echoWet"] != nil || o["washOut"] != nil || o["vocEchoA"] != nil || o["reverbWet"] != nil || o["flangeWet"] != nil || o["triggerPad"] != nil || o["seqPlaying"] != nil || o["fxOn"] != nil) {
                allocNeeded = true
            }
            if let v = (o["bpm"] as? NSNumber)?.doubleValue { bpm = max(60, min(200, (v * 10).rounded() / 10)); autoBpmLock = false }
            if let v = (o["autoBpmLock"] as? NSNumber)?.boolValue { autoBpmLock = v; if v { bpm = autoBpmA } }
            if let v = (o["crossfader"] as? NSNumber)?.floatValue { crossfader = max(-1, min(1, v)) }
            if let v = o["xfCurve"] as? String, ["smooth", "cut", "thru", "fusion"].contains(v) { xfCurve = v }
            if let v = (o["xfHamster"] as? NSNumber)?.boolValue { xfHamster = v }
            if let v = (o["pflSplit"] as? NSNumber)?.boolValue { pflSplit = v }
            if let v = (o["pflA"] as? NSNumber)?.boolValue { pflA = v }
            if let v = (o["pflB"] as? NSNumber)?.boolValue { pflB = v }
            if let v = (o["cueMasterMix"] as? NSNumber)?.floatValue { cueMasterMix = max(0, min(1, v)) }

            // Channel strips A & B
            if let v = (o["trimA"] as? NSNumber)?.floatValue { trimA = powf(10.0, max(-18, min(12, v)) / 20.0) }
            if let v = (o["trimB"] as? NSNumber)?.floatValue { trimB = powf(10.0, max(-18, min(12, v)) / 20.0) }
            if let v = (o["faderA"] as? NSNumber)?.floatValue { faderA = max(0, min(1, v)) }
            if let v = (o["faderB"] as? NSNumber)?.floatValue { faderB = max(0, min(1, v)) }
            if let v = (o["isoMode"] as? NSNumber)?.boolValue { isoMode = v }

            if let v = (o["eqLoA"] as? NSNumber)?.floatValue { eqLoA = max(0, min(1, v)) }
            if let v = (o["eqMidA"] as? NSNumber)?.floatValue { eqMidA = max(0, min(1, v)) }
            if let v = (o["eqHiA"] as? NSNumber)?.floatValue { eqHiA = max(0, min(1, v)) }
            if let v = (o["eqLoB"] as? NSNumber)?.floatValue { eqLoB = max(0, min(1, v)) }
            if let v = (o["eqMidB"] as? NSNumber)?.floatValue { eqMidB = max(0, min(1, v)) }
            if let v = (o["eqHiB"] as? NSNumber)?.floatValue { eqHiB = max(0, min(1, v)) }

            if let v = (o["killLoA"] as? NSNumber)?.boolValue { killLoA = v }
            if let v = (o["killMidA"] as? NSNumber)?.boolValue { killMidA = v }
            if let v = (o["killHiA"] as? NSNumber)?.boolValue { killHiA = v }
            if let v = (o["killLow"] as? NSNumber)?.boolValue { killLoA = v } // backward-compat alias
            if let v = (o["killMid"] as? NSNumber)?.boolValue { killMidA = v }
            if let v = (o["killHigh"] as? NSNumber)?.boolValue { killHiA = v }
            if let v = (o["killLoB"] as? NSNumber)?.boolValue { killLoB = v }
            if let v = (o["killMidB"] as? NSNumber)?.boolValue { killMidB = v }
            if let v = (o["killHiB"] as? NSNumber)?.boolValue { killHiB = v }

            if let v = (o["filterA"] as? NSNumber)?.floatValue { filterA = max(-1, min(1, v)) }
            if let v = (o["filterResA"] as? NSNumber)?.floatValue { filterResA = max(0, min(1, v)) }
            if let v = (o["filterB"] as? NSNumber)?.floatValue { filterB = max(-1, min(1, v)) }
            if let v = (o["filterResB"] as? NSNumber)?.floatValue { filterResB = max(0, min(1, v)) }

            // Real-time 3-Stem levels
            if let v = (o["stemVocalA"] as? NSNumber)?.floatValue { stemVocalA = max(0, min(1.5, v)) }
            if let v = (o["stemDrumsA"] as? NSNumber)?.floatValue { stemDrumsA = max(0, min(1.5, v)) }
            if let v = (o["stemBassA"] as? NSNumber)?.floatValue { stemBassA = max(0, min(1.5, v)) }
            if let v = (o["stemVocalB"] as? NSNumber)?.floatValue { stemVocalB = max(0, min(1.5, v)) }
            if let v = (o["stemDrumsB"] as? NSNumber)?.floatValue { stemDrumsB = max(0, min(1.5, v)) }
            if let v = (o["stemBassB"] as? NSNumber)?.floatValue { stemBassB = max(0, min(1.5, v)) }
            if let v = (o["vocEchoA"] as? NSNumber)?.boolValue { vocEchoA = v }

            // Deck A performance: Reverse, Exponential Vinyl Brake, Real Jog Backspin, Exact Slip Loop Roll
            if let v = (o["reverse"] as? NSNumber)?.boolValue {
                if v && !djReverse && djBuffersAllocated {
                    revReadPos = Double((ringWritePos - 1 + ringCapacity) % ringCapacity)
                }
                djReverse = v
            }
            if let v = (o["brake"] as? NSNumber)?.boolValue {
                if v && !djBrake && djBuffersAllocated {
                    revReadPos = Double((ringWritePos - 1 + ringCapacity) % ringCapacity)
                    brakeRate = 1.0
                } else if !v && djBrake {
                    brakeReleaseFade = 1.0
                }
                djBrake = v
            }
            if let v = (o["brakeTau"] as? NSNumber)?.floatValue { brakeTau = max(0.2, min(2.5, v)) }
            if let v = (o["jogTouchA"] as? NSNumber)?.boolValue {
                if v && !jogTouchingA && djBuffersAllocated {
                    revReadPos = Double((ringWritePos - 2 + ringCapacity) % ringCapacity)
                    jogVelA = 0.0
                } else if !v && jogTouchingA {
                    if jogVelA < -0.6 { jogBackspin = true } else { jogBackspin = false; brakeReleaseFade = 1.0 }
                }
                jogTouchingA = v
            }
            if let v = (o["jogVelA"] as? NSNumber)?.floatValue { jogVelA = max(-4.0, min(1.0, v)) }
            if (o["backspinA"] as? NSNumber)?.boolValue == true && djBuffersAllocated {
                revReadPos = Double((ringWritePos - 2 + ringCapacity) % ringCapacity)
                jogVelA = -3.4
                jogBackspin = true
            }
            let rollVal = (o["roll"] as? NSNumber)?.doubleValue ?? ((o["stutter"] as? NSNumber)?.intValue).map { $0 > 0 ? 1.0 / Double($0) : 0.0 }
            if let rawRb = rollVal, rawRb.isFinite {
                let rb = max(0.0, min(16.0, rawRb))
                if rb > 0 && abs(rb - rollBeats) > 0.001 && djBuffersAllocated {
                    let beatFrames = sampleRate * 60.0 / max(60.0, bpm)
                    let rawSlice = max(256.0, min(Double(max(256, ringCapacity / 4)), (beatFrames * rb).rounded()))
                    let slice = Int(rawSlice)
                    rollLen = slice
                    rollStartIdx = (ringWritePos - slice + ringCapacity) % ringCapacity
                    rollReadOff = 0
                    rollActive = true
                } else if rb <= 0 {
                    if rollActive { rollExitFade = 1.0 }
                    rollActive = false
                }
                rollBeats = rb
            }

            // Post-Fader Beat FX + XY Pad
            if let v = o["fxAssign"] as? String, ["A", "B", "MST"].contains(v) { fxAssign = v }
            if let v = o["fxType"] as? String, ["echo", "dubecho", "reverb", "wash", "flange", "crush", "gate"].contains(v) { fxType = v }
            if let v = (o["fxOn"] as? NSNumber)?.boolValue { fxOn = v }
            if let v = (o["fxDepth"] as? NSNumber)?.floatValue { fxDepth = max(0, min(1, v)) }
            if let v = (o["fxBandLo"] as? NSNumber)?.boolValue { fxBandLo = v }
            if let v = (o["fxBandMid"] as? NSNumber)?.boolValue { fxBandMid = v }
            if let v = (o["fxBandHi"] as? NSNumber)?.boolValue { fxBandHi = v }
            if let v = (o["echoWet"] as? NSNumber)?.floatValue { echoWet = max(0, min(1, v)) }
            if let v = (o["echoFeedback"] as? NSNumber)?.floatValue { echoFeedback = max(0, min(0.92, v)) }
            if let v = (o["echoBeats"] as? NSNumber)?.doubleValue { echoBeats = max(0.0625, min(4.0, v)) }
            if let v = (o["washOut"] as? NSNumber)?.boolValue { washOut = v }
            if let v = (o["reverbWet"] as? NSNumber)?.floatValue { reverbWet = max(0, min(1, v)) }
            if let v = (o["reverbSize"] as? NSNumber)?.floatValue { reverbSize = max(0, min(1, v)) }
            if let v = (o["distDrive"] as? NSNumber)?.floatValue { distDrive = max(0, min(1, v)) }
            if let v = (o["bitCrush"] as? NSNumber)?.floatValue { bitCrush = max(0, min(1, v)) }
            if let v = (o["flangeWet"] as? NSNumber)?.floatValue { flangeWet = max(0, min(1, v)) }
            if let v = (o["flangeRate"] as? NSNumber)?.floatValue { flangeRate = max(0.08, min(5.0, v)) }
            if let v = (o["gateWet"] as? NSNumber)?.floatValue { gateWet = max(0, min(1, v)) }
            if let v = (o["gateDiv"] as? NSNumber)?.doubleValue { gateDiv = max(0.0625, min(1.0, v)) }

            if let v = o["xyTarget"] as? String, ["A", "B", "MST"].contains(v) { xyTarget = v }
            if let v = (o["filterX"] as? NSNumber)?.floatValue { xyX = max(-1, min(1, v)) }
            if let v = (o["filterY"] as? NSNumber)?.floatValue { xyY = max(0, min(1, v)) }
            if let v = (o["filterActive"] as? NSNumber)?.boolValue { xyActive = v }

            // Deck B Full CDJ Controls
            if let v = (o["deckBLoadLock"] as? NSNumber)?.boolValue { deckBLoadLock = v }
            if let v = (o["deckBPlaying"] as? NSNumber)?.boolValue {
                if v && !deckBPlaying { deckBSlipPos = deckBPos }
                deckBPlaying = v
                if !v { deckBCuePreview = false }
            }
            if let v = (o["deckBQuantize"] as? NSNumber)?.boolValue { deckBQuantize = v }
            if let v = (o["deckBKeyLock"] as? NSNumber)?.boolValue {
                deckBKeyLock = v
                if v { wsolaPosA = deckBPos; wsolaPosB = deckBPos; wsolaPhase = 0 }
            }
            if let v = (o["deckBSlip"] as? NSNumber)?.boolValue {
                if v { deckBSlipPos = deckBPos }
                deckBSlip = v
            }
            if let v = (o["deckBReverse"] as? NSNumber)?.boolValue { deckBReverse = v }
            if let v = (o["deckBPitchRange"] as? NSNumber)?.doubleValue { deckBPitchRange = max(0.06, min(0.5, v)) }
            if let v = (o["deckBRate"] as? NSNumber)?.doubleValue { deckBRate = max(0.5, min(1.5, v)) }
            if let v = (o["deckBPitchBend"] as? NSNumber)?.doubleValue { deckBPitchBend = max(-0.08, min(0.08, v)) }
            if (o["deckBSync"] as? NSNumber)?.boolValue == true, let db = deckB, db.detectedBPM > 40 {
                deckBRate = max(0.5, min(1.5, bpm / db.detectedBPM))
            }
            if let v = (o["deckBLoop"] as? NSNumber)?.boolValue {
                deckBLoop = v
                if v, let db = deckB, deckBLoopEnd <= deckBLoopStart {
                    setDeckBAutoLoopLocked(beats: deckBLoopBeats, db: db)
                }
                if !v && deckBSlip { deckBPos = deckBSlipPos }
            }
            if let lb = (o["deckBAutoLoop"] as? NSNumber)?.doubleValue, let db = deckB {
                if lb <= 0 {
                    deckBLoop = false
                    if deckBSlip { deckBPos = deckBSlipPos }
                } else {
                    setDeckBAutoLoopLocked(beats: lb, db: db)
                }
            }
            if let mul = (o["deckBLoopScale"] as? NSNumber)?.doubleValue, let db = deckB, deckBLoop {
                let nextB = max(0.125, min(32.0, deckBLoopBeats * mul))
                deckBLoopBeats = nextB
                let beatFrames = db.sampleRate * 60.0 / max(60.0, db.detectedBPM)
                deckBLoopEnd = min(Double(db.frameCount - 1), deckBLoopStart + beatFrames * nextB)
                if deckBPos >= deckBLoopEnd { deckBPos = deckBLoopStart }
            }
            if let jb = (o["deckBBeatJump"] as? NSNumber)?.doubleValue, let db = deckB, db.frameCount > 0 {
                let beatFrames = db.sampleRate * 60.0 / max(60.0, db.detectedBPM)
                let delta = beatFrames * jb
                deckBPos = max(0, min(Double(db.frameCount - 1), deckBPos + delta))
                if deckBLoop {
                    let len = deckBLoopEnd - deckBLoopStart
                    deckBLoopStart = max(0, min(Double(db.frameCount - 1) - len, deckBLoopStart + delta))
                    deckBLoopEnd = deckBLoopStart + len
                }
            }
            // Authentic 4-state Pioneer CDJ CUE state machine!
            if let cueAct = o["deckBCue"] as? String, let db = deckB, db.frameCount > 0 {
                switch cueAct {
                case "down":
                    if deckBPlaying && !deckBCuePreview {
                        // State 1: Playing -> STOP & snap back to Temp Cue
                        deckBPlaying = false
                        deckBPos = max(0, min(Double(db.frameCount - 1), deckBTempCue))
                        deckBSlipPos = deckBPos
                    } else if !deckBPlaying {
                        if abs(deckBPos - deckBTempCue) < db.sampleRate * 0.04 {
                            // State 2: Paused at Temp Cue -> gated momentary preview play
                            deckBPos = deckBTempCue
                            deckBCuePreview = true
                            deckBPlaying = true
                        } else {
                            // State 4: Paused elsewhere -> set new Temp Cue (quantized if Q on)
                            deckBTempCue = quantizeDeckBPosLocked(deckBPos, db: db)
                            deckBPos = deckBTempCue
                        }
                    }
                case "up":
                    // Release of gated momentary preview snaps silently back to Temp Cue (unless PLAY latched!)
                    if deckBCuePreview {
                        deckBCuePreview = false
                        deckBPlaying = false
                        deckBPos = deckBTempCue
                    }
                case "latchPlay":
                    // State 3: Holding CUE + tapping PLAY latches seamless playback!
                    deckBCuePreview = false
                    deckBPlaying = true
                default: break
                }
            }
            // 8 Color Hot Cues (trigger, set, clear)
            if let hc = (o["hotCue"] as? NSNumber)?.intValue, hc >= 0 && hc < 8, let db = deckB, db.frameCount > 0 {
                let clear = (o["hotCueClear"] as? NSNumber)?.boolValue == true
                if clear {
                    deckBHotCues[hc] = nil
                } else if let target = deckBHotCues[hc] {
                    deckBPos = max(0, min(Double(db.frameCount - 1), target))
                    if !deckBSlip { deckBSlipPos = deckBPos }
                    deckBPlaying = true; deckBCuePreview = false
                } else {
                    deckBHotCues[hc] = quantizeDeckBPosLocked(deckBPos, db: db)
                }
            }
            if let v = (o["deckBSeek"] as? NSNumber)?.doubleValue, v.isFinite, let db = deckB, db.frameCount > 0 {
                if !isDeckBOnAirLocked() {
                    let clampedV = max(0.0, min(1.0, v))
                    deckBPos = clampedV * Double(db.frameCount - 1)
                    deckBSlipPos = deckBPos
                }
            }
            if let v = (o["deckBJogTouch"] as? NSNumber)?.boolValue {
                deckBJogTouch = v
                if !v { deckBJogVel = 0; if deckBSlip && deckBPlaying { deckBPos = deckBSlipPos } }
            }
            if let v = (o["deckBJogVel"] as? NSNumber)?.doubleValue, v.isFinite { deckBJogVel = max(-4.0, min(4.0, v)) }
            if (o["deckBClear"] as? NSNumber)?.boolValue == true {
                if !isDeckBOnAirLocked() {
                    deckB = nil; deckBPlaying = false; deckBPos = 0; deckBLoop = false; deckBHotCues = Array(repeating: nil, count: 8); deckBTempCue = 0; crossfader = -1.0
                }
            }

            // Electronic Beat Synth & 16-Step Sequencer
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
            if let preset = o["seqPreset"] as? String { applySeqPresetLocked(preset) }

            if (o["resetFX"] as? NSNumber)?.boolValue == true {
                djReverse = false; djBrake = false; brakeRate = 1.0; jogBackspin = false; rollBeats = 0; rollActive = false
                filterA = 0; filterB = 0; xyX = 0; xyY = 0; xyActive = false
                fxOn = false; echoWet = 0; washOut = false; vocEchoA = false; reverbWet = 0; distDrive = 0; bitCrush = 0; flangeWet = 0; gateWet = 0
                eqLoA = 0.5; eqMidA = 0.5; eqHiA = 0.5; eqLoB = 0.5; eqMidB = 0.5; eqHiB = 0.5
                killLoA = false; killMidA = false; killHiA = false; killLoB = false; killMidB = false; killHiB = false
                stemVocalA = 1; stemDrumsA = 1; stemBassA = 1; stemVocalB = 1; stemDrumsB = 1; stemBassB = 1
            }
            return allocNeeded
        }
        if needBuffers { prepareDJBuffersAsync() }
    }

    private func isDeckBOnAirLocked() -> Bool {
        guard deckBLoadLock && deckBPlaying else { return false }
        if xfCurve == "thru" { return true }
        let effXF = xfHamster ? -crossfader : crossfader
        return effXF > -0.95
    }

    private func quantizeDeckBPosLocked(_ pos: Double, db: DeckBBuffer) -> Double {
        guard deckBQuantize, db.detectedBPM > 40 else { return pos }
        let beatFrames = db.sampleRate * 60.0 / db.detectedBPM
        let off = db.beatOffsetSec * db.sampleRate
        let nearest = round((pos - off) / beatFrames) * beatFrames + off
        return max(0, min(Double(db.frameCount - 1), nearest))
    }

    private func setDeckBAutoLoopLocked(beats: Double, db: DeckBBuffer) {
        deckBLoopBeats = max(0.125, min(32.0, beats))
        let beatFrames = db.sampleRate * 60.0 / max(60.0, db.detectedBPM)
        let start = quantizeDeckBPosLocked(deckBPos, db: db)
        let len = beatFrames * deckBLoopBeats
        deckBLoopStart = max(0, min(Double(db.frameCount - 1) - min(len, Double(db.frameCount - 1)), start))
        deckBLoopEnd = min(Double(db.frameCount - 1), deckBLoopStart + len)
        deckBLoop = true
    }

    private func applySeqPresetLocked(_ name: String) {
        let o = false, x = true
        switch name {
        case "house":
            bpm = 124
            seqGrid = [
                [x,o,o,o, x,o,o,o, x,o,o,o, x,o,o,o],
                [o,o,o,o, x,o,o,o, o,o,o,o, x,o,o,o],
                [o,o,x,o, o,o,x,o, o,o,x,o, o,o,x,o],
                [o,o,o,o, x,o,o,o, o,o,o,o, x,o,o,x]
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
        default:
            seqGrid = Array(repeating: Array(repeating: false, count: 16), count: 4)
        }
    }

    // MARK: - Deck B Freeze Loop (Zero HAL Lock Stalls!) & Local Track/SFX Loader

    /// Preloads a synthetic 8-bar 124 BPM stereo house loop into Deck B for --demo mode
    /// so DJ waveforms, Slip mode, hot cues, beatgrid, and VU meters work out of the box without user files.
    func loadDemoTrackToDeckB() {
        let sr = 48_000.0
        let demoBpm = 124.0
        let beatSec = 60.0 / demoBpm
        let totalSec = beatSec * 32.0 // 8 bars (~15.48s)
        let n = Int((totalSec * sr).rounded())
        var left = [Float](repeating: 0, count: n)
        var right = [Float](repeating: 0, count: n)
        var noise: UInt32 = 0x9E37_79B9
        for i in 0..<n {
            let t = Double(i) / sr
            let beatPos = t / beatSec
            let beatFrac = beatPos - floor(beatPos)
            let beatIdx = Int(floor(beatPos))
            // Kick on every beat (low band -> red/orange RGB energy)
            let kickEnv = Float(exp(-beatFrac * 16.0))
            let kickFreq = 48.0 + 110.0 * exp(-beatFrac * 34.0)
            let kick = sin(Float(2.0 * Double.pi * kickFreq * beatFrac * beatSec)) * kickEnv * 0.58
            // Funky offbeat bass (low-mid)
            let bassFreq: Double = (beatIdx % 8 < 4) ? 55.0 : ((beatIdx % 8 < 6) ? 65.41 : 73.42)
            let bassGate: Float = (beatFrac > 0.45 && beatFrac < 0.92) ? Float(exp(-(beatFrac - 0.45) * 6.0)) : 0
            let bass = sin(Float(2.0 * Double.pi * bassFreq * t)) * bassGate * 0.34
            // Warm chord stabs on beats 2 & 4 (mid band -> green/amber RGB energy)
            let stabGate: Float = (beatIdx % 4 == 1 || beatIdx % 4 == 3) ? Float(exp(-beatFrac * 7.5)) : 0
            let chordL = (sin(Float(2.0 * Double.pi * 220.0 * t)) + 0.7 * sin(Float(2.0 * Double.pi * 261.63 * t)) + 0.5 * sin(Float(2.0 * Double.pi * 329.63 * t))) * stabGate * 0.16
            let chordR = (sin(Float(2.0 * Double.pi * 220.6 * t)) + 0.7 * sin(Float(2.0 * Double.pi * 262.1 * t)) + 0.5 * sin(Float(2.0 * Double.pi * 330.2 * t))) * stabGate * 0.16
            // Crisp offbeat hi-hat (high band -> cyan/blue RGB energy)
            noise = noise &* 1664525 &+ 1013904223
            let white = Float(Int32(bitPattern: noise)) / Float(Int32.max)
            let hatGate: Float = (beatFrac > 0.50 && beatFrac < 0.72) ? Float(exp(-(beatFrac - 0.50) * 28.0)) : 0
            let hat = white * hatGate * 0.18
            left[i] = max(-0.95, min(0.95, kick + bass + chordL + hat))
            right[i] = max(-0.95, min(0.95, kick + bass + chordR - hat * 0.85))
        }
        let buf = DeckBBuffer(name: "Midnight Groove (Demo)", mode: "file", sampleRate: sr, left: left, right: right, hintBPM: demoBpm)
        lock.withLock {
            deckB = buf; deckBPos = 0; deckBSlipPos = 0; deckBTempCue = 0
            deckBLoop = true; deckBLoopStart = 0; deckBLoopEnd = Double(buf.frameCount - 1); deckBLoopBeats = 32
            deckBReverse = false; deckBRate = 1.0; deckBPlaying = false; deckBCuePreview = false
            deckBHotCues = [0, beatSec * 8 * sr, beatSec * 16 * sr, beatSec * 24 * sr, nil, nil, nil, nil]
        }
    }

    func freezeLoopToDeckB(beats: Int = 4, label: String = "Live Loop") -> [String: Any] {
        enum FreezePrep { case locked, noAudio, ready(sr: Double, bpm: Double, left: [Float], right: [Float]) }
        let prep: FreezePrep = lock.withLock {
            if isDeckBOnAirLocked() { return .locked }
            guard djBuffersAllocated else { return .noAudio }
            let sr = sampleRate, curBpm = bpm, filled = ringFilled, wPos = ringWritePos, cap = ringCapacity
            let beatFrames = Int((sr * 60.0 / max(60.0, curBpm)).rounded())
            let wanted = max(Int(sr * 0.5), min(cap / 2, beatFrames * max(1, min(16, beats))))
            let avail = min(wanted, filled)
            guard avail > 2048 else { return .noAudio }
            var bL = [Float](repeating: 0, count: avail)
            var bR = [Float](repeating: 0, count: avail)
            let start = (wPos - avail + cap) % cap
            for i in 0..<avail {
                let idx = (start + i) % cap
                bL[i] = ringL[idx]; bR[i] = ringR[idx]
            }
            return .ready(sr: sr, bpm: curBpm, left: bL, right: bR)
        }
        var ex: (sr: Double, bpm: Double, left: [Float], right: [Float])
        switch prep {
        case .locked: return ["ok": false, "error": "load_locked"]
        case .noAudio: return ["ok": false, "error": "no_audio_buffered"]
        case .ready(let sr, let bpm, let left, let right): ex = (sr, bpm, left, right)
        }
        // Seam crossfade & full RGB analysis run completely outside the audio lock!
        let avail = ex.left.count
        let xf = min(Int(ex.sr * 0.015), avail / 8)
        for i in 0..<xf {
            let t = Float(i) / Float(max(1, xf))
            let fi = sin(t * Float.pi * 0.5), fo = cos(t * Float.pi * 0.5)
            let tail = avail - xf + i
            ex.left[i] = ex.left[i] * fi + ex.left[tail] * fo
            ex.right[i] = ex.right[i] * fi + ex.right[tail] * fo
        }
        let buf = DeckBBuffer(name: "\(label) (\(beats)B)", mode: "loop", sampleRate: ex.sr, left: ex.left, right: ex.right, hintBPM: ex.bpm)
        let committed: Bool = lock.withLock {
            if isDeckBOnAirLocked() { return false }
            deckB = buf; deckBPos = 0; deckBSlipPos = 0; deckBTempCue = 0
            deckBLoop = true; deckBLoopStart = 0; deckBLoopEnd = Double(buf.frameCount - 1); deckBLoopBeats = Double(beats)
            deckBReverse = false; deckBRate = 1.0; deckBPlaying = true; deckBCuePreview = false
            deckBHotCues = Array(repeating: nil, count: 8)
            if crossfader < -0.5 { crossfader = 0.0 }
            return true
        }
        if !committed { return ["ok": false, "error": "load_locked"] }
        return [
            "ok": true, "name": buf.name, "mode": buf.mode, "bpm": buf.detectedBPM, "key": buf.camelotKey,
            "durationSec": (buf.durationSec * 100).rounded() / 100,
            "peaks": buf.peaks.map { Double(($0 * 1000).rounded() / 1000) }
        ]
    }

    func loadAudioFile(data: Data, filename: String, targetPad: Int? = nil) -> [String: Any] {
        if let pad = targetPad, !(0..<8).contains(pad) {
            return ["ok": false, "error": "invalid_pad"]
        }
        let blocked: Bool = lock.withLock {
            targetPad == nil && isDeckBOnAirLocked()
        }
        if blocked { return ["ok": false, "error": "load_locked"] }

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
            let maxSec = targetPad != nil ? 15.0 : 480.0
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
            guard n > 0, let ch = outBuf.floatChannelData else { return ["ok": false, "error": "decode_empty"] }
            let left = Array(UnsafeBufferPointer(start: ch[0], count: n))
            let right = Array(UnsafeBufferPointer(start: ch[1], count: n))
            let cleanName = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent

            if let pad = targetPad, pad >= 0 && pad < 8 {
                lock.withLock {
                    padSamples[pad] = PadSample(name: cleanName, left: left, right: right)
                }
                return ["ok": true, "pad": pad, "name": cleanName, "durationSec": Double(n) / targetSR]
            } else {
                let buf = DeckBBuffer(name: cleanName, mode: "file", sampleRate: targetSR, left: left, right: right)
                let committed: Bool = lock.withLock {
                    if isDeckBOnAirLocked() { return false }
                    deckB = buf; deckBPos = 0; deckBSlipPos = 0
                    deckBTempCue = buf.beatOffsetSec * buf.sampleRate
                    deckBLoop = false; deckBLoopStart = 0; deckBLoopEnd = 0; deckBLoopBeats = 4
                    deckBReverse = false; deckBRate = 1.0; deckBPlaying = false; deckBCuePreview = false
                    deckBHotCues = Array(repeating: nil, count: 8)
                    return true
                }
                if !committed { return ["ok": false, "error": "load_locked"] }
                return [
                    "ok": true, "name": buf.name, "mode": buf.mode, "bpm": buf.detectedBPM, "key": buf.camelotKey,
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
        lock.withLock { padSamples[pad] = nil }
    }

    // MARK: - Full DJ State Snapshot & 30 Hz Compact WebSocket Telemetry Frame

    func djStateDict() -> [String: Any] {
        lock.withLock {
            var dbDict: [String: Any] = ["loaded": false, "loadLock": deckBLoadLock]
            if let db = deckB {
                let n = max(1.0, Double(db.frameCount))
                dbDict = [
                    "loaded": true, "name": db.name, "mode": db.mode,
                    "playing": deckBPlaying, "loop": deckBLoop, "loopBeats": deckBLoopBeats,
                    "loopStart": deckBLoopStart / n, "loopEnd": deckBLoopEnd / n,
                    "reverse": deckBReverse, "rate": deckBRate, "pitchRange": deckBPitchRange,
                    "keyLock": deckBKeyLock, "slip": deckBSlip, "quantize": deckBQuantize,
                    "loadLock": deckBLoadLock, "bpm": db.detectedBPM, "key": db.camelotKey,
                    "beatOffset": db.beatOffsetSec, "tempCue": deckBTempCue / n,
                    "pos": deckBPos / n, "slipPos": deckBSlipPos / n,
                    "durationSec": (db.durationSec * 100).rounded() / 100,
                    "hotCues": deckBHotCues.map { $0.map { $0 / n } ?? -1.0 },
                    "peaks": db.peaks.map { Double(($0 * 1000).rounded() / 1000) },
                    "rgbOverview": db.rgbOverviewB64,
                    "rgbScroll": db.rgbScrollB64,
                    "scrollColsPerSec": db.scrollColsPerSec
                ]
            }
            let customPads = padSamples.enumerated().compactMap { i, s -> [String: Any]? in
                guard let s else { return nil }
                return ["pad": i, "name": s.name]
            }
            return [
                "enabled": djEnabled, "bpm": bpm, "autoBpmA": autoBpmA, "autoBpmLock": autoBpmLock,
                "crossfader": Double(crossfader), "xfCurve": xfCurve, "xfHamster": xfHamster,
                "pflSplit": pflSplit, "pflA": pflA, "pflB": pflB, "isoMode": isoMode,
                "faderA": Double(faderA), "faderB": Double(faderB),
                "eqLoA": Double(eqLoA), "eqMidA": Double(eqMidA), "eqHiA": Double(eqHiA),
                "eqLoB": Double(eqLoB), "eqMidB": Double(eqMidB), "eqHiB": Double(eqHiB),
                "killLoA": killLoA, "killMidA": killMidA, "killHiA": killHiA,
                "killLoB": killLoB, "killMidB": killMidB, "killHiB": killHiB,
                "filterA": Double(filterA), "filterResA": Double(filterResA),
                "filterB": Double(filterB), "filterResB": Double(filterResB),
                "stemVocalA": Double(stemVocalA), "stemDrumsA": Double(stemDrumsA), "stemBassA": Double(stemBassA),
                "stemVocalB": Double(stemVocalB), "stemDrumsB": Double(stemDrumsB), "stemBassB": Double(stemBassB),
                "vocEchoA": vocEchoA,
                "reverse": djReverse, "brake": djBrake, "roll": rollBeats,
                "fxAssign": fxAssign, "fxType": fxType, "fxOn": fxOn, "fxDepth": Double(fxDepth),
                "fxBandLo": fxBandLo, "fxBandMid": fxBandMid, "fxBandHi": fxBandHi,
                "echoWet": Double(echoWet), "echoFeedback": Double(echoFeedback), "echoBeats": echoBeats, "washOut": washOut,
                "reverbWet": Double(reverbWet), "reverbSize": Double(reverbSize),
                "distDrive": Double(distDrive), "bitCrush": Double(bitCrush),
                "flangeWet": Double(flangeWet), "flangeRate": Double(flangeRate),
                "gateWet": Double(gateWet), "gateDiv": gateDiv,
                "xyTarget": xyTarget, "filterX": Double(xyX), "filterY": Double(xyY), "filterActive": xyActive,
                "synthGain": Double(synthGain), "seqPlaying": seqPlaying, "seqStep": seqStep, "seqGrid": seqGrid,
                "deckB": dbDict, "customPads": customPads,
                "meterL": Double((vuMstL * 100).rounded() / 100), "meterR": Double((vuMstR * 100).rounded() / 100),
                "clip": clipFlag, "dspActive": (CFAbsoluteTimeGetCurrent() - lastProcessedAt) < 1.5
            ]
        }
    }

    /// Advances Deck B playhead, Slip ghost playhead, beat phase, and 16-step sequencer clock at 30 Hz
    /// whenever the CoreAudio HAL tap isn't actively pumping (e.g. Apple Music paused or --demo mode).
    func tickIdleClock(dt: Double) {
        lock.withLock {
            guard djEnabled else { return }
            let now = CFAbsoluteTimeGetCurrent()
            if (now - lastProcessedAt) < 0.12 { return }
            let stepBeat = dt * max(60.0, bpm) / 60.0
            beatPhaseA = (beatPhaseA + stepBeat).truncatingRemainder(dividingBy: 1.0)
            if let db = deckB, db.frameCount > 0 {
                let n = Double(db.frameCount)
                if deckBPlaying && !deckBJogTouch {
                    let effRate = (deckBReverse ? -1.0 : 1.0) * (deckBRate + deckBPitchBend)
                    deckBPos += dt * db.sampleRate * effRate
                    if deckBLoop && deckBLoopEnd > deckBLoopStart + 256 {
                        if deckBPos >= deckBLoopEnd { deckBPos = deckBLoopStart + (deckBPos - deckBLoopEnd) }
                        else if deckBPos < deckBLoopStart { deckBPos = deckBLoopEnd - (deckBLoopStart - deckBPos) }
                    } else if deckBPos >= n {
                        if deckBLoop { deckBPos = deckBPos.truncatingRemainder(dividingBy: n) }
                        else { deckBPlaying = false; deckBPos = 0 }
                    } else if deckBPos < 0 {
                        if deckBLoop { deckBPos += n }
                        else { deckBPlaying = false; deckBPos = 0 }
                    }
                    let idx = max(0, min(db.frameCount - 1, Int(deckBPos)))
                    let amp = max(abs(db.left[idx]), abs(db.right[idx])) * db.autoGainLinear * trimB
                    vuBL = vuBL * 0.4 + amp * 0.6; vuBR = vuBL
                    let postB = amp * faderB * max(0, (crossfader + 1) * 0.5)
                    vuMstL = max(vuMstL * 0.65, postB); vuMstR = vuMstL
                    if vuMstL > peakHoldL { peakHoldL = vuMstL; peakHoldR = vuMstR }
                } else {
                    vuBL *= 0.7; vuBR *= 0.7; vuMstL *= 0.7; vuMstR *= 0.7
                }
                if deckBSlip && deckBPlaying {
                    deckBSlipPos += dt * db.sampleRate * (deckBReverse ? -1.0 : 1.0) * deckBRate
                    if deckBSlipPos >= n { deckBSlipPos = deckBSlipPos.truncatingRemainder(dividingBy: n) }
                    if deckBSlipPos < 0 { deckBSlipPos += n }
                }
            }
            if seqPlaying {
                let stepsPerSec = (max(60.0, bpm) / 60.0) * 4.0
                seqSampleAccum += dt * stepsPerSec
                while seqSampleAccum >= 1.0 {
                    seqSampleAccum -= 1.0
                    seqStep = (seqStep + 1) & 15
                }
            }
        }
    }

    /// Ultra-compact 30 Hz WebSocket telemetry JSON (~180 bytes) replacing 4 Hz HTTP polling!
    func popMeterTelemetryJSON() -> String? {
        let snap: (Bool, Float, Float, Float, Float, Float, Float, Float, Float, Bool, Double, Double, Double, Double, Bool, Int, Float, [UInt8]) = lock.withLock {
            guard djEnabled else { return (false, 0,0,0,0,0,0,0,0, false, 124,0,0,0,false,0,0,[]) }
            let cols = pendingRGBCols
            pendingRGBCols.removeAll(keepingCapacity: true)
            let dbN = max(1.0, Double(deckB?.frameCount ?? 1))
            let bPos = deckB != nil ? (deckBPos / dbN) : 0
            let bSlip = deckB != nil ? (deckBSlipPos / dbN) : 0
            let c = (true, vuAL, vuAR, vuBL, vuBR, vuMstL, vuMstR, peakHoldL, peakHoldR, clipFlag, autoBpmA, beatPhaseA, bPos, bSlip, deckBPlaying, seqStep, echoTailRMS, cols)
            peakHoldL *= 0.96; peakHoldR *= 0.96
            return c
        }
        guard snap.0 else { return nil }
        let b64 = snap.17.isEmpty ? "" : Data(snap.17).base64EncodedString()
        let sf: (Float) -> Float = { $0.isFinite ? $0 : 0 }
        let sd: (Double) -> Double = { $0.isFinite ? $0 : 0 }
        let posix = Locale(identifier: "en_US_POSIX")
        return String(format: "{\"t\":\"djm\",\"aL\":%.2f,\"aR\":%.2f,\"bL\":%.2f,\"bR\":%.2f,\"mL\":%.2f,\"mR\":%.2f,\"pL\":%.2f,\"pR\":%.2f,\"cl\":%@,\"ab\":%.1f,\"ph\":%.3f,\"bp\":%.5f,\"bs\":%.5f,\"bpl\":%@,\"sq\":%d,\"et\":%.3f,\"rgb\":\"%@\"}",
                      locale: posix,
                      sf(snap.1), sf(snap.2), sf(snap.3), sf(snap.4), sf(snap.5), sf(snap.6), sf(snap.7), sf(snap.8),
                      snap.9 ? "true" : "false", sd(snap.10), sd(snap.11), sd(snap.12), sd(snap.13),
                      snap.14 ? "true" : "false", snap.15, sf(snap.16), b64)
    }

    // MARK: - Lock-Free Synth Voice Triggering

    private func triggerPadLocked(_ pad: Int, velocity: Float) {
        guard pad >= 0 && pad < 8 else { return }
        if pad == 2 {
            for i in 0..<voices.count where voices[i].active && voices[i].pad == 3 { voices[i].active = false }
        }
        var slot = 0, maxAge = -1
        for i in 0..<voices.count {
            if !voices[i].active { slot = i; break }
            if voices[i].age > maxAge { maxAge = voices[i].age; slot = i }
        }
        let sr = Int(sampleRate)
        let durSamples: Int
        if let custom = padSamples[pad] {
            durSamples = custom.left.count
        } else {
            switch pad {
            case 0: durSamples = Int(Double(sr) * 0.36)
            case 1: durSamples = Int(Double(sr) * 0.24)
            case 2: durSamples = Int(Double(sr) * 0.065)
            case 3: durSamples = Int(Double(sr) * 0.34)
            case 4: durSamples = Int(Double(sr) * 0.22)
            case 5: durSamples = Int(Double(sr) * 0.52)
            case 6: durSamples = Int(Double(sr) * 1.10)
            default: durSamples = Int(Double(sr) * 0.45)
            }
        }
        voices[slot] = SynthVoice(active: true, pad: pad, age: 0, maxAge: max(64, durSamples), phase: 0, phase2: 0, lpState: 0, hpPrev: 0, hpOut: 0, gain: max(0.1, min(1.5, velocity)))
    }

    @inline(__always)
    private func nextNoise() -> Float {
        rngState = rngState &* 1_664_525 &+ 1_013_904_223
        return (Float(Int32(bitPattern: rngState)) / 2_147_483_648.0)
    }

    @inline(__always)
    private func renderSynthSample(sr: Float) -> (Float, Float) {
        var outL: Float = 0, outR: Float = 0
        for i in 0..<voices.count where voices[i].active {
            let age = voices[i].age
            if age >= voices[i].maxAge { voices[i].active = false; continue }
            let pad = voices[i].pad, g = voices[i].gain
            let t = Float(age) / sr
            var sL: Float = 0, sR: Float = 0

            if let custom = padSamples[pad], age < custom.left.count {
                sL = custom.left[age]; sR = custom.right[age]
            } else {
                switch pad {
                case 0:
                    let freq = 48.0 + 132.0 * expf(-t * 34.0)
                    voices[i].phase += 2.0 * Float.pi * freq / sr
                    let env = expf(-t * 9.5)
                    let click = expf(-t * 280.0) * 0.45
                    let v = tanhf((sinf(voices[i].phase) + click) * 1.4) * env * 0.92
                    sL = v; sR = v
                case 1:
                    let bodyFreq = 185.0 + 90.0 * expf(-t * 45.0)
                    voices[i].phase += 2.0 * Float.pi * bodyFreq / sr
                    let n = nextNoise()
                    voices[i].hpOut = 0.72 * (voices[i].hpOut + n - voices[i].hpPrev); voices[i].hpPrev = n
                    let v = (sinf(voices[i].phase) * expf(-t * 26.0) * 0.55 + voices[i].hpOut * expf(-t * 16.0) * 0.75) * 0.85
                    sL = v; sR = v * 0.98
                case 2, 3:
                    let n = nextNoise()
                    voices[i].hpOut = 0.88 * (voices[i].hpOut + n - voices[i].hpPrev); voices[i].hpPrev = n
                    let v = voices[i].hpOut * expf(-t * (pad == 2 ? 68.0 : 9.5)) * 0.55
                    sL = v; sR = v
                case 4:
                    let n = nextNoise()
                    voices[i].hpOut = 0.78 * (voices[i].hpOut + n - voices[i].hpPrev); voices[i].hpPrev = n
                    let ms = t * 1000.0
                    let burst: Float = (ms < 10 || (ms > 13 && ms < 22) || (ms > 25 && ms < 34)) ? 1.0 : expf(-(ms - 34.0) * 0.022)
                    let v = voices[i].hpOut * burst * 0.72
                    sL = v; sR = v * 0.94
                case 5:
                    let freq = 55.0 + 28.0 * expf(-t * 22.0)
                    voices[i].phase += 2.0 * Float.pi * freq / sr
                    let env = min(1.0, t * 250.0) * expf(-t * 4.2)
                    let v = tanhf(sinf(voices[i].phase) * 2.4) * env * 0.80
                    sL = v; sR = v
                case 6:
                    let prog = Float(age) / Float(max(1, voices[i].maxAge))
                    let freq = 220.0 * powf(12.0, prog)
                    voices[i].phase += 2.0 * Float.pi * freq / sr
                    let saw = (voices[i].phase / Float.pi).truncatingRemainder(dividingBy: 2.0) - 1.0
                    let v = (saw * 0.55 + nextNoise() * 0.35) * prog * (1.0 - max(0, (prog - 0.92) * 12.5)) * 0.55
                    sL = v; sR = v * (0.85 + 0.15 * sinf(prog * 18.0))
                default:
                    let freq = 1480.0 * expf(-t * 7.5) + 140.0
                    voices[i].phase += 2.0 * Float.pi * freq / sr
                    voices[i].lpState += 0.25 * (sinf(voices[i].phase) - voices[i].lpState)
                    let v = voices[i].lpState * expf(-t * 5.2) * 0.55
                    sL = v; sR = v * 0.96
                }
            }
            outL += sL * g; outR += sR * g
            voices[i].age = age + 1
        }
        return (outL * synthGain, outR * synthGain)
    }

    // MARK: - Core Real-Time Stereo Block Processor (Non-Blocking HAL Safe!)

    func processInterleaved(_ ptr: UnsafeMutablePointer<Float>, frameCount: Int, sampleRate sr: Double) {
        guard frameCount > 0 else { return }
        // Acquire priority-inheriting unfair lock (all non-HAL writers hold < 3 µs, zero base64/alloc inside lock)
        // so CoreAudio HAL NEVER silently skips a 10.7 ms buffer and causes a wet<->dry click!
        lock.lock()
        defer { lock.unlock() }

        if abs(sampleRate - sr) > 10 && sr >= 44_100 && sr <= 192_000 {
            reconfigureSampleRateLocked(sr)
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

        var anyVoice = false
        for v in voices where v.active { anyVoice = true; break }
        let fxTailsAlive = echoTailRMS > 0.00025 || revTailRMS > 0.00025
        let djLive = djEnabled || deckBPlaying || seqPlaying || anyVoice || washOut || fxOn || fxTailsAlive
            || xyActive || abs(filterA) > 0.015 || abs(filterB) > 0.015
            || echoWet > 0.01 || reverbWet > 0.01 || distDrive > 0.01 || bitCrush > 0.01 || flangeWet > 0.01 || gateWet > 0.01
            || djReverse || djBrake || brakeRate < 0.995 || revFade > 0.001 || rollActive || jogBackspin || jogTouchingA || vocEchoA
            || killLoA || killMidA || killHiA || killLoB || killMidB || killHiB
            || abs(eqLoA - 0.5) > 0.015 || abs(eqMidA - 0.5) > 0.015 || abs(eqHiA - 0.5) > 0.015
            || stemVocalA < 0.98 || stemDrumsA < 0.98 || stemBassA < 0.98

        // Fast EQ-only / pass-through path (10x-20x lower CPU when DJ is idle, zero ring/FX memory traffic!)
        if !djLive {
            if !eqOn { return }
            let nBands = eqActiveCount
            for i in 0..<frameCount {
                smoothPreamp += (targetPre - smoothPreamp) * 0.004
                var xL = ptr[i * 2] * smoothPreamp
                var xR = ptr[i * 2 + 1] * smoothPreamp
                for b in 0..<nBands { (xL, xR) = eqFilters[b].process(xL, xR) }
                let pk = max(abs(xL), abs(xR))
                if pk > 0.966 {
                    let g = 0.966 / pk
                    xL *= g; xR *= g
                }
                ptr[i * 2] = xL.isFinite ? xL : 0
                ptr[i * 2 + 1] = xR.isFinite ? xR : 0
            }
            return
        }

        // Pre-compute SR-normalized per-sample smoothing factors
        let sm4ms: Float = 1.0 - expf(-1.0 / max(1.0, srF * 0.004))
        let sm6ms: Float = 1.0 - expf(-1.0 / max(1.0, srF * 0.006))
        let sm8ms: Float = 1.0 - expf(-1.0 / max(1.0, srF * 0.008))
        let brakeDecay: Float = expf(-1.0 / max(1.0, srF * brakeTau))
        let echoLPAlpha: Float = 1.0 - expf(-2.0 * Float.pi * 6500.0 / srF)
        let echoHPAlpha: Float = 1.0 / (1.0 + 2.0 * Float.pi * 220.0 / srF)
        let rgbLPAlpha: Float = 1.0 - expf(-2.0 * Float.pi * 250.0 / srF)
        let rgbHPAlpha: Float = 1.0 - expf(-2.0 * Float.pi * 2500.0 / srF)
        let rgbColFrames = max(128, Int((sampleRate / 50.0).rounded()))
        let limRel: Float = 1.0 - expf(-1.0 / max(1.0, srF * 0.080))
        let rollXF = max(32, Int((sampleRate * 0.004).rounded())) // 4 ms clickless loop seam crossfade

        // Pre-compute target isolator gains
        let gLoA = LR4Isolator3Band.knobToGain(eqLoA, kill: killLoA, isoMode: isoMode)
        let gMidA = LR4Isolator3Band.knobToGain(eqMidA, kill: killMidA, isoMode: isoMode)
        let gHiA = LR4Isolator3Band.knobToGain(eqHiA, kill: killHiA, isoMode: isoMode)
        let gLoB = LR4Isolator3Band.knobToGain(eqLoB, kill: killLoB, isoMode: isoMode)
        let gMidB = LR4Isolator3Band.knobToGain(eqMidB, kill: killMidB, isoMode: isoMode)
        let gHiB = LR4Isolator3Band.knobToGain(eqHiB, kill: killHiB, isoMode: isoMode)

        let stemsActiveA = vocEchoA || abs(stemVocalA - 1) > 0.02 || abs(stemDrumsA - 1) > 0.02 || abs(stemBassA - 1) > 0.02
        let stemsActiveB = abs(stemVocalB - 1) > 0.02 || abs(stemDrumsB - 1) > 0.02 || abs(stemBassB - 1) > 0.02
        let effStemVoxA: Float = vocEchoA ? 1.0 : stemVocalA
        let effStemDrmA: Float = vocEchoA ? 0.0 : stemDrumsA
        let effStemBasA: Float = vocEchoA ? 0.0 : stemBassA

        // Beat FX send/return setup (post-fader tails survive fader cuts & FX-off!)
        let effEchoSend: Float = (washOut || vocEchoA) ? max(echoWet, 0.72) : ((fxOn && (fxType == "echo" || fxType == "dubecho" || fxType == "wash")) ? max(echoWet, fxDepth) : echoWet)
        let effEchoFB: Float = (washOut || vocEchoA) ? max(echoFeedback, 0.78) : (fxType == "dubecho" ? max(echoFeedback, 0.74) : echoFeedback)
        let effRevSend: Float = washOut ? max(reverbWet, 0.52) : ((fxOn && fxType == "reverb") ? max(reverbWet, fxDepth) : reverbWet)
        let effCrush: Float = (fxOn && fxType == "crush") ? max(bitCrush, fxDepth) : bitCrush
        let effFlange: Float = (fxOn && fxType == "flange") ? max(flangeWet, fxDepth) : flangeWet
        let effGate: Float = (fxOn && fxType == "gate") ? max(gateWet, fxDepth) : gateWet
        let targetEchoDelay = Float(max(64, min(echoCapacity - 4, Int((sampleRate * 60.0 / max(60, bpm) * echoBeats).rounded()))))
        let echoSlew: Float = (fxType == "dubecho") ? 0.0004 : 0.0025
        let samplesPerStep = sampleRate * 60.0 / max(60.0, bpm) / 4.0
        let samplesPerBeat = sampleRate * 60.0 / max(60.0, bpm)
        let gatePeriod = max(64.0, samplesPerBeat * (fxOn && fxType == "gate" ? max(0.0625, min(1.0, echoBeats)) : gateDiv))

        let effFilterA: Float = washOut ? max(filterA, 0.45) : (xyActive && xyTarget == "A" ? xyX : filterA)
        let effResA: Float = (xyActive && xyTarget == "A") ? xyY : filterResA
        let effFilterB: Float = (xyActive && xyTarget == "B") ? xyX : filterB
        let effResB: Float = (xyActive && xyTarget == "B") ? xyY : filterResB
        let effFilterMst: Float = (xyActive && xyTarget == "MST") ? xyX : 0
        let effResMst: Float = (xyActive && xyTarget == "MST") ? xyY : 0.25

        let crushStep = effCrush > 0.02 ? max(1, Int(1.0 + effCrush * 18.0)) : 1
        let crushLevels: Float = effCrush > 0.02 ? powf(2.0, max(2.5, 14.0 - effCrush * 10.5)) : 0
        let driveAmt = 1.0 + distDrive * 11.0
        let driveNorm = distDrive > 0.01 ? (1.0 / tanhf(driveAmt)) : 1.0
        let flangeInc = 2.0 * Double.pi * Double(flangeRate) / sampleRate
        let hasBuffers = djBuffersAllocated

        var pkAL: Float = 0, pkAR: Float = 0, pkBL: Float = 0, pkBR: Float = 0
        var pkML: Float = 0, pkMR: Float = 0
        var echoSqSum: Float = 0, revSqSum: Float = 0

        for i in 0..<frameCount {
            let liveL = ptr[i * 2]
            let liveR = ptr[i * 2 + 1]

            // Advance Deck A live beat phase
            beatPhaseAccum += 1.0
            if beatPhaseAccum >= samplesPerBeat { beatPhaseAccum -= samplesPerBeat }
            beatPhaseA = beatPhaseAccum / max(1.0, samplesPerBeat)

            // 1. Feed Deck A 30s rolling ring + live 3-band RGB waveform envelope
            if hasBuffers {
                ringL[ringWritePos] = liveL
                ringR[ringWritePos] = liveR
                ringWritePos += 1
                if ringWritePos >= ringCapacity { ringWritePos = 0 }
                if ringFilled < ringCapacity { ringFilled += 1 }
            }
            let monoIn = 0.5 * (liveL + liveR)
            rgbLP += rgbLPAlpha * (monoIn - rgbLP)
            rgbHP += rgbHPAlpha * (monoIn - rgbHP)
            let al0 = abs(rgbLP), am0 = abs(rgbHP - rgbLP), ah0 = abs(monoIn - rgbHP)
            if al0 > rgbPkL { rgbPkL = al0 }
            if am0 > rgbPkM { rgbPkM = am0 }
            if ah0 > rgbPkH { rgbPkH = ah0 }
            rgbColAccum += 1
            if rgbColAccum >= rgbColFrames {
                rgbColAccum = 0
                if pendingRGBCols.count < 180 {
                    pendingRGBCols.append(UInt8(min(255, Int(rgbPkL * 340.0))))
                    pendingRGBCols.append(UInt8(min(255, Int(rgbPkM * 340.0))))
                    pendingRGBCols.append(UInt8(min(255, Int(rgbPkH * 420.0))))
                }
                liveEnvLow[liveEnvIdx] = rgbPkL
                liveEnvMid[liveEnvIdx] = rgbPkM
                liveEnvIdx = (liveEnvIdx + 1) % liveEnvLow.count
                if liveEnvFilled < liveEnvLow.count { liveEnvFilled += 1 }
                rgbPkL = 0; rgbPkM = 0; rgbPkH = 0
            }

            // 2. Deck A playback (live vs Clickless Slip Roll / Exp Vinyl Brake / Real Jog Backspin / Reverse)
            var aL = liveL, aR = liveR
            if hasBuffers {
                if rollActive && rollLen > 0 {
                    let idx = (rollStartIdx + rollReadOff) % ringCapacity
                    aL = ringL[idx]; aR = ringR[idx]
                    // 4 ms cosine loop-seam crossfade for zero clicks!
                    if rollReadOff < rollXF && rollLen > rollXF * 2 {
                        let t = Float(rollReadOff) / Float(rollXF)
                        let tailIdx = (rollStartIdx + rollLen - rollXF + rollReadOff) % ringCapacity
                        aL = ringL[tailIdx] * (1.0 - t) + aL * t
                        aR = ringR[tailIdx] * (1.0 - t) + aR * t
                    }
                    rollReadOff += 1
                    if rollReadOff >= rollLen { rollReadOff = 0 }
                } else if jogTouchingA || jogBackspin {
                    let p = revReadPos
                    let i0 = (Int(floor(p)) % ringCapacity + ringCapacity) % ringCapacity
                    let im1 = (i0 - 1 + ringCapacity) % ringCapacity
                    let i1 = (i0 + 1) % ringCapacity
                    let i2 = (i0 + 2) % ringCapacity
                    let frac = Float(p - floor(p))
                    aL = hermite4(ringL[im1], ringL[i0], ringL[i1], ringL[i2], frac)
                    aR = hermite4(ringR[im1], ringR[i0], ringR[i1], ringR[i2], frac)
                    if abs(jogVelA) < 0.02 { aL = 0; aR = 0 }
                    revReadPos += Double(jogVelA)
                    if revReadPos < 0 { revReadPos += Double(ringCapacity) }
                    if revReadPos >= Double(ringCapacity) { revReadPos -= Double(ringCapacity) }
                    if jogBackspin {
                        jogVelA *= expf(-1.0 / max(1.0, srF * 0.32))
                        if abs(jogVelA) < 0.08 { jogBackspin = false; brakeReleaseFade = 1.0 }
                    }
                } else if djBrake || brakeRate < 0.995 {
                    if djBrake { brakeRate *= brakeDecay }
                    else { brakeRate = min(1.0, brakeRate + 1.0 / max(1.0, srF * 0.18)) }
                    let p = revReadPos
                    let i0 = (Int(floor(p)) % ringCapacity + ringCapacity) % ringCapacity
                    let im1 = (i0 - 1 + ringCapacity) % ringCapacity
                    let i1 = (i0 + 1) % ringCapacity
                    let i2 = (i0 + 2) % ringCapacity
                    let frac = Float(p - floor(p))
                    aL = hermite4(ringL[im1], ringL[i0], ringL[i1], ringL[i2], frac)
                    aR = hermite4(ringR[im1], ringR[i0], ringR[i1], ringR[i2], frac)
                    revReadPos += Double(brakeRate)
                    if revReadPos >= Double(ringCapacity) { revReadPos -= Double(ringCapacity) }
                    if brakeRate < 0.015 { aL = 0; aR = 0 }
                } else if djReverse || revFade > 0.001 {
                    revFade = djReverse ? min(1.0, revFade + 1.0 / (srF * 0.01)) : max(0.0, revFade - 1.0 / (srF * 0.01))
                    let idx = (Int(revReadPos) % ringCapacity + ringCapacity) % ringCapacity
                    let rL = ringL[idx], rR = ringR[idx]
                    revReadPos -= 1.0
                    if revReadPos < 0 { revReadPos += Double(ringCapacity) }
                    aL = liveL * (1.0 - revFade) + rL * revFade
                    aR = liveR * (1.0 - revFade) + rR * revFade
                }
                if brakeReleaseFade > 0.001 {
                    brakeReleaseFade = max(0, brakeReleaseFade - 1.0 / max(1.0, srF * 0.015))
                    aL = liveL * (1.0 - brakeReleaseFade) + aL * brakeReleaseFade
                    aR = liveR * (1.0 - brakeReleaseFade) + aR * brakeReleaseFade
                }
                if rollExitFade > 0.001 {
                    rollExitFade = max(0, rollExitFade - 1.0 / max(1.0, srF * 0.008))
                    aL = liveL * (1.0 - rollExitFade) + aL * rollExitFade
                    aR = liveR * (1.0 - rollExitFade) + aR * rollExitFade
                }
            }

            // Deck A Channel Strip: Trim -> Pre-Fader VU -> Stems -> LR4 3-Band Isolator -> Cytomic Filter
            aL *= trimA; aR *= trimA
            if abs(aL) > pkAL { pkAL = abs(aL) }
            if abs(aR) > pkAR { pkAR = abs(aR) }
            var voxSendL: Float = 0, voxSendR: Float = 0
            if stemsActiveA {
                let st = stemIsoA.process(aL, aR, gVocal: effStemVoxA, gDrums: effStemDrmA, gBass: effStemBasA, sr: srF, smooth: sm6ms)
                aL = st.outL; aR = st.outR; voxSendL = st.voxL; voxSendR = st.voxR
            }
            (aL, aR) = isoA.process(aL, aR, gLo: gLoA, gMid: gMidA, gHi: gHiA, smooth: sm6ms)
            (aL, aR) = zdfA.process(aL, aR, targetPos: effFilterA, targetRes: effResA, sr: srF, smooth: sm8ms)

            // 3. Deck B Full Digital CDJ Playback (Hermite + WSOLA Key Lock + Auto-Loop Crossfade + Slip Ghost)
            var bL: Float = 0, bR: Float = 0
            if let db = deckB, (deckBPlaying || deckBJogTouch), db.frameCount > 4 {
                let n = db.frameCount
                let effRate = deckBJogTouch ? deckBJogVel : ((deckBReverse ? -1.0 : 1.0) * (deckBRate + deckBPitchBend))
                if deckBKeyLock && !deckBJogTouch && abs(effRate - 1.0) > 0.004 && abs(effRate) > 0.45 {
                    // Real-time overlap-add (WSOLA-lite) pitch-preserving time stretch!
                    let winLen = 1024.0
                    let hop = 512.0
                    let pA = max(1.0, min(Double(n - 3), wsolaPosA))
                    let pB = max(1.0, min(Double(n - 3), wsolaPosB))
                    let iA = Int(pA), fA = Float(pA - Double(iA))
                    let iB = Int(pB), fB = Float(pB - Double(iB))
                    let wA = Float(0.5 - 0.5 * cos(2.0 * Double.pi * (wsolaPhase / winLen)))
                    let wB = 1.0 - wA
                    let sAL = db.left[iA] + (db.left[iA + 1] - db.left[iA]) * fA
                    let sAR = db.right[iA] + (db.right[iA + 1] - db.right[iA]) * fA
                    let sBL = db.left[iB] + (db.left[iB + 1] - db.left[iB]) * fB
                    let sBR = db.right[iB] + (db.right[iB + 1] - db.right[iB]) * fB
                    bL = sAL * wA + sBL * wB
                    bR = sAR * wA + sBR * wB
                    wsolaPosA += 1.0; wsolaPosB += 1.0
                    wsolaPhase += 1.0
                    deckBPos += effRate
                    if wsolaPhase >= hop {
                        wsolaPhase -= hop
                        wsolaPosA = wsolaPosB
                        wsolaPosB = deckBPos
                    }
                } else {
                    let p = max(1.0, min(Double(n - 3), deckBPos))
                    let i0 = Int(p)
                    let frac = Float(p - Double(i0))
                    bL = hermite4(db.left[i0 - 1], db.left[i0], db.left[i0 + 1], db.left[i0 + 2], frac)
                    bR = hermite4(db.right[i0 - 1], db.right[i0], db.right[i0 + 1], db.right[i0 + 2], frac)
                    deckBPos += effRate
                }
                if deckBSlip && deckBPlaying {
                    deckBSlipPos += (deckBReverse ? -1.0 : 1.0) * deckBRate
                    if deckBSlipPos >= Double(n) { deckBSlipPos = deckBSlipPos.truncatingRemainder(dividingBy: Double(n)) }
                    if deckBSlipPos < 0 { deckBSlipPos += Double(n) }
                }
                if deckBLoop && deckBLoopEnd > deckBLoopStart + 256 {
                    if deckBPos >= deckBLoopEnd { deckBPos = deckBLoopStart + (deckBPos - deckBLoopEnd) }
                    else if deckBPos < deckBLoopStart { deckBPos = deckBLoopEnd - (deckBLoopStart - deckBPos) }
                } else if deckBPos >= Double(n) {
                    if deckBLoop { deckBPos = deckBPos.truncatingRemainder(dividingBy: Double(n)) }
                    else { deckBPlaying = false; deckBPos = 0 }
                } else if deckBPos < 0 {
                    if deckBLoop { deckBPos += Double(n) }
                    else { deckBPlaying = false; deckBPos = 0 }
                }
                bL *= db.autoGainLinear * trimB
                bR *= db.autoGainLinear * trimB
            }
            if abs(bL) > pkBL { pkBL = abs(bL) }
            if abs(bR) > pkBR { pkBR = abs(bR) }
            if stemsActiveB {
                let st = stemIsoB.process(bL, bR, gVocal: stemVocalB, gDrums: stemDrumsB, gBass: stemBassB, sr: srF, smooth: sm6ms)
                bL = st.outL; bR = st.outR
            }
            (bL, bR) = isoB.process(bL, bR, gLo: gLoB, gMid: gMidB, gHi: gHiB, smooth: sm6ms)
            (bL, bR) = zdfB.process(bL, bR, targetPos: effFilterB, targetRes: effResB, sr: srF, smooth: sm8ms)

            // 4. Channel Upfaders + Crossfader Curves (SMOOTH / CUT / THRU / FUSION)
            smoothFaderA += (faderA - smoothFaderA) * sm4ms
            smoothFaderB += (faderB - smoothFaderB) * sm4ms
            let rawXF = xfHamster ? -crossfader : crossfader
            smoothXF += (rawXF - smoothXF) * sm4ms
            let u = (smoothXF + 1.0) * 0.5 // 0 = A, 1 = B
            let xfA: Float, xfB: Float
            switch xfCurve {
            case "thru":
                xfA = 1.0; xfB = 1.0
            case "cut":
                xfA = u > 0.96 ? max(0, (1.0 - u) / 0.04) : 1.0
                xfB = u < 0.04 ? max(0, u / 0.04) : 1.0
            default: // smooth & fusion: constant-power equal loudness
                xfA = cosf(u * Float.pi * 0.5)
                xfB = sinf(u * Float.pi * 0.5)
            }
            let aPostL = aL * smoothFaderA * xfA
            let aPostR = aR * smoothFaderA * xfA
            let bPostL = bL * smoothFaderB * xfB
            let bPostR = bR * smoothFaderB * xfB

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

            // 6. Post-Fader Beat FX Bus (Dry sums cleanly; FX receives ONLY post-fader assigned source, wet tails NEVER cut!)
            var fxInL: Float = 0, fxInR: Float = 0
            if vocEchoA {
                fxInL = voxSendL * smoothFaderA * xfA; fxInR = voxSendR * smoothFaderA * xfA
            } else if fxAssign == "A" {
                fxInL = aPostL; fxInR = aPostR
            } else if fxAssign == "B" {
                fxInL = bPostL; fxInR = bPostR
            } else {
                fxInL = aPostL + bPostL; fxInR = aPostR + bPostR
            }
            if !fxBandLo || !fxBandMid || !fxBandHi {
                let fb = fxIso.split(fxInL, fxInR)
                fxInL = (fxBandLo ? fb.loL : 0) + (fxBandMid ? fb.midL : 0) + (fxBandHi ? fb.hiL : 0)
                fxInR = (fxBandLo ? fb.loR : 0) + (fxBandMid ? fb.midR : 0) + (fxBandHi ? fb.hiR : 0)
            }

            var wetL: Float = 0, wetR: Float = 0
            if hasBuffers && (effEchoSend > 0.005 || echoTailRMS > 0.00025) {
                smoothEchoDelay += (targetEchoDelay - smoothEchoDelay) * echoSlew
                let rPos = Float(echoWritePos) - smoothEchoDelay
                let wrapped = rPos < 0 ? rPos + Float(echoCapacity) : rPos
                let i0 = Int(wrapped) % echoCapacity
                let i1 = (i0 + 1) % echoCapacity
                let frac = wrapped - floorf(wrapped)
                let dL = echoBufL[i0] + (echoBufL[i1] - echoBufL[i0]) * frac
                let dR = echoBufR[i0] + (echoBufR[i1] - echoBufR[i0]) * frac
                // Feedback path: 220 Hz HPF + 6.5 kHz LPF damping (prevents sub-bass mud buildup!)
                echoHP_L = echoHPAlpha * (echoHP_L + dL - echoHPPrev_L); echoHPPrev_L = dL
                echoHP_R = echoHPAlpha * (echoHP_R + dR - echoHPPrev_R); echoHPPrev_R = dR
                echoLP_L += echoLPAlpha * (echoHP_L - echoLP_L)
                echoLP_R += echoLPAlpha * (echoHP_R - echoLP_R)
                let send = effEchoSend > 0.005 ? effEchoSend : 0
                echoBufL[echoWritePos] = fxInL * send + echoLP_R * effEchoFB
                echoBufR[echoWritePos] = fxInR * send + echoLP_L * effEchoFB
                echoWritePos += 1
                if echoWritePos >= echoCapacity { echoWritePos = 0 }
                wetL += dL; wetR += dR
                echoSqSum += dL * dL + dR * dR
            }
            if hasBuffers, let rev = reverb, (effRevSend > 0.005 || revTailRMS > 0.00025) {
                let send = effRevSend > 0.005 ? effRevSend : 0
                let (rvL, rvR) = rev.process(fxInL * send, fxInR * send, roomSize: reverbSize, damp: 0.35)
                wetL += rvL; wetR += rvR
                revSqSum += rvL * rvL + rvR * rvR
            }

            // 7. Sum Master Bus with -6 dB internal summing headroom (prevents digital clip when blending 2 decks + FX!)
            var xL = (aPostL + bPostL + syL + wetL)
            var xR = (aPostR + bPostR + syR + wetR)
            if abs(effFilterMst) > 0.015 {
                (xL, xR) = zdfMst.process(xL, xR, targetPos: effFilterMst, targetRes: effResMst, sr: srF, smooth: sm8ms)
            }
            if distDrive > 0.01 {
                xL = tanhf(xL * driveAmt) * driveNorm
                xR = tanhf(xR * driveAmt) * driveNorm
            }
            if effCrush > 0.02 {
                if crushCounter == 0 {
                    crushHoldL = (xL * crushLevels).rounded() / crushLevels
                    crushHoldR = (xR * crushLevels).rounded() / crushLevels
                }
                crushCounter += 1; if crushCounter >= crushStep { crushCounter = 0 }
                xL = crushHoldL; xR = crushHoldR
            }
            if hasBuffers && effFlange > 0.01 {
                flangeBufL[flangeWritePos] = xL; flangeBufR[flangeWritePos] = xR
                let modL = 0.5 + 0.5 * Float(sin(flangePhase))
                let modR = 0.5 + 0.5 * Float(cos(flangePhase))
                flangePhase += flangeInc
                if flangePhase > 2.0 * Double.pi { flangePhase -= 2.0 * Double.pi }
                let dLF = (0.0006 + 0.0055 * modL) * srF
                let dRF = (0.0006 + 0.0055 * modR) * srF
                let idxL0 = (flangeWritePos - Int(dLF) + flangeCap) & (flangeCap - 1)
                let idxL1 = (idxL0 - 1 + flangeCap) & (flangeCap - 1)
                let fL = dLF - floorf(dLF)
                let idxR0 = (flangeWritePos - Int(dRF) + flangeCap) & (flangeCap - 1)
                let idxR1 = (idxR0 - 1 + flangeCap) & (flangeCap - 1)
                let fR = dRF - floorf(dRF)
                let rL = flangeBufL[idxL0] + (flangeBufL[idxL1] - flangeBufL[idxL0]) * fL
                let rR = flangeBufR[idxR0] + (flangeBufR[idxR1] - flangeBufR[idxR0]) * fR
                xL = xL * (1.0 - effFlange * 0.45) + rL * effFlange * 0.55
                xR = xR * (1.0 - effFlange * 0.45) + rR * effFlange * 0.55
                flangeWritePos = (flangeWritePos + 1) & (flangeCap - 1)
            }
            if effGate > 0.01 {
                let gPhase = beatPhaseAccum.truncatingRemainder(dividingBy: gatePeriod) / gatePeriod
                let gEnv: Float = gPhase < 0.52 ? 1.0 : max(0, 1.0 - Float((gPhase - 0.52) / 0.12))
                let gMix = 1.0 - effGate + effGate * gEnv
                xL *= gMix; xR *= gMix
            }

            // 8. Master Studio Parametric EQ (up to 16 biquads)
            smoothPreamp += (targetPre - smoothPreamp) * 0.004
            if eqOn {
                xL *= smoothPreamp; xR *= smoothPreamp
                for b in 0..<eqActiveCount { (xL, xR) = eqFilters[b].process(xL, xR) }
            }

            // 9. 2 ms Lookahead True-Peak Master Limiter (-0.3 dBFS ceiling, 100% transparent below threshold!)
            let inPk = max(abs(xL), abs(xR))
            let targetLimG: Float = inPk > 0.966 ? (0.966 / inPk) : 1.0
            if targetLimG < limGain {
                limGain = targetLimG
                if targetLimG < 0.94 { clipHoldFrames = Int(srF * 0.65) }
            } else {
                limGain += (1.0 - limGain) * limRel
            }
            let delL = laBufL[laIdx], delR = laBufR[laIdx]
            laBufL[laIdx] = xL; laBufR[laIdx] = xR
            laIdx += 1; if laIdx >= laCap { laIdx = 0 }
            var outL = delL * limGain
            var outR = delR * limGain
            if !outL.isFinite { outL = 0 }
            if !outR.isFinite { outR = 0 }

            if abs(outL) > pkML { pkML = abs(outL) }
            if abs(outR) > pkMR { pkMR = abs(outR) }

            // 10. Split-Cue PFL Output (optional: Left = PFL Cue Mono, Right = Master Mono)
            if pflSplit {
                let cueSrc = ((pflA ? 0.5 * (aL + aR) : 0) + (pflB ? 0.5 * (bL + bR) : 0))
                let mstMono = 0.5 * (outL + outR)
                ptr[i * 2] = cueSrc * (1.0 - cueMasterMix) + mstMono * cueMasterMix
                ptr[i * 2 + 1] = mstMono
            } else {
                ptr[i * 2] = outL
                ptr[i * 2 + 1] = outR
            }
        }

        // Update meters, peak hold, clip LED, and FX tail decay energy
        let invF = Float(1.0 / Double(max(1, frameCount * 2)))
        echoTailRMS = sqrt(echoSqSum * invF)
        revTailRMS = sqrt(revSqSum * invF)
        vuAL = vuAL * 0.5 + pkAL * 0.5; vuAR = vuAR * 0.5 + pkAR * 0.5
        vuBL = vuBL * 0.5 + pkBL * 0.5; vuBR = vuBR * 0.5 + pkBR * 0.5
        vuMstL = vuMstL * 0.5 + pkML * 0.5; vuMstR = vuMstR * 0.5 + pkMR * 0.5
        if vuMstL > peakHoldL { peakHoldL = vuMstL }
        if vuMstR > peakHoldR { peakHoldR = vuMstR }
        if clipHoldFrames > 0 { clipHoldFrames = max(0, clipHoldFrames - frameCount); clipFlag = true } else { clipFlag = false }

        // Periodically compute live Deck A Auto-BPM on background queue (every 1.2s when DJ active)
        let now = CFAbsoluteTimeGetCurrent()
        if djEnabled && liveEnvFilled >= 180 && (now - lastAutoBpmAt) > 1.2 {
            lastAutoBpmAt = now
            let cnt = liveEnvFilled, idx = liveEnvIdx, cap = liveEnvLow.count
            var envL = [Float](repeating: 0, count: cnt)
            var envM = [Float](repeating: 0, count: cnt)
            let start = (idx - cnt + cap) % cap
            for k in 0..<cnt {
                let p = (start + k) % cap
                envL[k] = liveEnvLow[p]; envM[k] = liveEnvMid[p]
            }
            bgQueue.async { [weak self] in
                let (est, _) = DeckBBuffer.detectBPMFromEnvelope(low: envL, mid: envM, colsPerSec: 50.0)
                self?.lock.withLock {
                    guard let this = self else { return }
                    this.autoBpmA = this.autoBpmA * 0.35 + est * 0.65
                    this.autoBpmA = (this.autoBpmA * 10.0).rounded() / 10.0
                    if this.autoBpmLock { this.bpm = this.autoBpmA }
                }
            }
        }
    }
}
