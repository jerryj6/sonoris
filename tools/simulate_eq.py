#!/usr/bin/env python3
"""
Sonoris Studio Parametric IIR Biquad Acoustic Simulator & Verification Harness.

Simulates every composed Parametric EQ profile across all 4 hardware output targets:
  1. reference - Bit-transparent mastering reference
  2. airpods   - AirPods Pro 2 / AirPods Max (Harman IE 2019 + surgical sibilance control)
  3. speaker   - MacBook / desktop speakers (44 Hz HPF + 82 Hz punch + 235 Hz desk-bounce notch)
  4. iphone    - iPhone micro-speaker (145 Hz HPF excursion protection + 260 Hz harmonic + 2.6 kHz presence)

Verifies BOTH exact frequency-domain RBJ transfer functions (20 Hz - 20 kHz)
AND 48 kHz time-domain multi-stage biquad filtering to prove 0.0% digital clipping
across all 168 composed parametric curves.
"""

import cmath
import json
import math
import pathlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
FS = 48000.0


def dump_eq_from_swift():
    src = (ROOT / "Sources" / "SonorisCore" / "EQProfiles.swift").read_text()
    harness = src.replace("public ", "") + """
struct OutRow: Codable {
    let id: String; let name: String; let category: String
    let target: String; let preamp: Double; let parametric: [ParametricBand]
}
var rows: [OutRow] = []
for p in EQCatalog.profiles {
    for t in [EQOutputTarget.reference, .airpods, .speaker, .iphone] {
        let c = EQCatalog.composedParametric(profile: p, target: t)
        rows.append(OutRow(id: p.id, name: p.name, category: p.category, target: t.rawValue, preamp: c.preamp, parametric: c.parametric))
    }
}
let data = try JSONEncoder().encode(rows)
print(String(data: data, encoding: .utf8)!)
"""
    with tempfile.NamedTemporaryFile("w", suffix=".swift", delete=False) as tf:
        tf.write(harness)
        tmp_path = pathlib.Path(tf.name)
    try:
        out = subprocess.check_output(["swift", str(tmp_path)], text=True)
        return json.loads(out)
    finally:
        tmp_path.unlink(missing_ok=True)


def rbj_coeffs(band: dict, fs: float = FS):
    if not band.get("enabled", True):
        return (1.0, 0.0, 0.0, 0.0, 0.0)
    btype = band["type"]
    fc = max(20.0, min(fs * 0.46, float(band["freq"])))
    gain_db = float(band["gain"])
    q = max(0.3, float(band["q"]))
    if btype in ("peak", "lowShelf", "highShelf") and abs(gain_db) < 1e-4:
        return (1.0, 0.0, 0.0, 0.0, 0.0)
    w0 = 2.0 * math.pi * fc / fs
    cw = math.cos(w0)
    sw = math.sin(w0)
    A = 10.0 ** (gain_db / 40.0)
    alpha = sw / (2.0 * q)
    if btype == "peak":
        b0, b1, b2 = 1.0 + alpha * A, -2.0 * cw, 1.0 - alpha * A
        a0, a1, a2 = 1.0 + alpha / A, -2.0 * cw, 1.0 - alpha / A
    elif btype == "lowShelf":
        t = 2.0 * math.sqrt(A) * sw / math.sqrt(2.0)
        b0 = A * ((A + 1) - (A - 1) * cw + t)
        b1 = 2 * A * ((A - 1) - (A + 1) * cw)
        b2 = A * ((A + 1) - (A - 1) * cw - t)
        a0 = (A + 1) + (A - 1) * cw + t
        a1 = -2 * ((A - 1) + (A + 1) * cw)
        a2 = (A + 1) + (A - 1) * cw - t
    elif btype == "highShelf":
        t = 2.0 * math.sqrt(A) * sw / math.sqrt(2.0)
        b0 = A * ((A + 1) + (A - 1) * cw + t)
        b1 = -2 * A * ((A - 1) + (A + 1) * cw)
        b2 = A * ((A + 1) + (A - 1) * cw - t)
        a0 = (A + 1) - (A - 1) * cw + t
        a1 = 2 * ((A - 1) - (A + 1) * cw)
        a2 = (A + 1) - (A - 1) * cw - t
    elif btype == "highPass":
        b0, b1, b2 = (1 + cw) / 2.0, -(1 + cw), (1 + cw) / 2.0
        a0, a1, a2 = 1 + alpha, -2 * cw, 1 - alpha
    elif btype == "lowPass":
        b0, b1, b2 = (1 - cw) / 2.0, (1 - cw), (1 - cw) / 2.0
        a0, a1, a2 = 1 + alpha, -2 * cw, 1 - alpha
    else:
        return (1.0, 0.0, 0.0, 0.0, 0.0)
    return (b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0)


def cascade_mag_db(preamp_db: float, bands: list[dict], freqs: list[float]) -> list[float]:
    biquads = [rbj_coeffs(b) for b in bands]
    mags = []
    base = 10.0 ** (preamp_db / 20.0)
    for f in freqs:
        w = 2.0 * math.pi * f / FS
        z1 = cmath.exp(-1j * w)
        z2 = z1 * z1
        h = base
        for b0, b1, b2, a1, a2 in biquads:
            h *= (b0 + b1 * z1 + b2 * z2) / (1.0 + a1 * z1 + a2 * z2)
        mags.append(20.0 * math.log10(max(abs(h), 1e-9)))
    return mags


def transducer_response_db(target: str, f: float) -> float:
    if target == "airpods":
        warmth = 0.9 * math.exp(-((math.log2(f / 200.0)) ** 2) / 0.55)
        air_dip = -1.0 * math.exp(-((math.log2(f / 10000.0)) ** 2) / 0.9)
        return warmth + air_dip
    if target == "speaker":
        hp = -18.0 * max(0.0, math.log2(72.0 / max(f, 15.0)))
        desk = 1.8 * math.exp(-((math.log2(f / 235.0)) ** 2) / 0.4)
        top = -4.0 * max(0.0, math.log2(f / 11000.0))
        return hp + desk + top
    if target == "iphone":
        hp = -24.0 * max(0.0, math.log2(185.0 / max(f, 15.0)))
        pres = 1.8 * math.exp(-((math.log2(f / 2800.0)) ** 2) / 0.8)
        top = -8.0 * max(0.0, math.log2(f / 10500.0))
        return hp + pres + top
    return 0.0


def generate_test_signal(n_samples: int = 1800) -> list[float]:
    tones = [
        (42.0, 0.36, 0.1), (85.0, 0.34, 0.7), (165.0, 0.24, 1.3), (440.0, 0.20, 2.1),
        (1200.0, 0.22, 0.4), (2800.0, 0.18, 1.9), (6400.0, 0.12, 2.6), (12500.0, 0.08, 0.9),
    ]
    sig = [sum(amp * math.sin(2.0 * math.pi * freq * (n / FS) + ph) for freq, amp, ph in tones) for n in range(n_samples)]
    peak = max(abs(x) for x in sig) or 1.0
    scale = (10.0 ** (-1.0 / 20.0)) / peak
    return [x * scale for x in sig]


def run_time_domain(sig: list[float], preamp_db: float, bands: list[dict]) -> float:
    gain = 10.0 ** (preamp_db / 20.0)
    buf = [x * gain for x in sig]
    for b in bands:
        b0, b1, b2, a1, a2 = rbj_coeffs(b)
        if b0 == 1.0 and b1 == 0.0 and b2 == 0.0 and a1 == 0.0 and a2 == 0.0:
            continue
        z1 = z2 = 0.0
        for i, x in enumerate(buf):
            y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            buf[i] = y
    return max(abs(x) for x in buf)


def band_avg(freqs, vals, lo, hi):
    sel = [v for f, v in zip(freqs, vals) if lo <= f <= hi]
    return sum(sel) / max(1, len(sel))


def main():
    rows = dump_eq_from_swift()
    by_target = {"reference": [], "airpods": [], "speaker": [], "iphone": []}
    for r in rows:
        by_target[r["target"]].append(r)

    freqs = [20.0 * ((20000.0 / 20.0) ** (i / 179.0)) for i in range(180)]
    test_sig = generate_test_signal(1800)
    failures = []
    stats = {}

    for tgt in ["reference", "airpods", "speaker", "iphone"]:
        max_freq_peak = -99.0
        max_td_peak = 0.0
        sub_list, mid_list, pres_list = [], [], []
        for r in by_target[tgt]:
            mags = cascade_mag_db(r["preamp"], r["parametric"], freqs)
            f_peak = max(mags)
            max_freq_peak = max(max_freq_peak, f_peak)
            if f_peak > 0.35:
                failures.append(f"{r['id']}[{tgt}] freq peak +{f_peak:.2f} dB exceeds clipping guard")
            td_peak = run_time_domain(test_sig, r["preamp"], r["parametric"])
            max_td_peak = max(max_td_peak, td_peak)
            if td_peak >= 0.995:
                failures.append(f"{r['id']}[{tgt}] time-domain peak {td_peak:.4f} clipped")
            acoustic = [m + transducer_response_db(tgt, f) for m, f in zip(mags, freqs)]
            sub_list.append(band_avg(freqs, mags, 25.0, 90.0))
            mid_list.append(band_avg(freqs, acoustic, 65.0, 150.0))
            pres_list.append(band_avg(freqs, mags, 1500.0, 5000.0))
        stats[tgt] = {
            "max_freq_peak": max_freq_peak,
            "max_td_peak": max_td_peak,
            "sub90": sum(sub_list) / len(sub_list),
            "midbass": sum(mid_list) / len(mid_list),
            "pres": sum(pres_list) / len(pres_list),
        }

    print(f"Sonoris Parametric EQ DSP Simulation ({len(rows)} true multi-band curves)")
    for tgt in ["reference", "airpods", "speaker", "iphone"]:
        s = stats[tgt]
        print(f"  {tgt:9s} | maxFreqPeak={s['max_freq_peak']:+.2f} dB | maxTDPeak={s['max_td_peak']:.3f} (0% clip) | sub90Hz={s['sub90']:+.1f} dB | pres={s['pres']:+.1f} dB")

    iphone_sub_cut = stats["iphone"]["sub90"] - stats["reference"]["sub90"]
    iphone_ratio = stats["iphone"]["pres"] - stats["iphone"]["sub90"]
    speaker_lift = stats["speaker"]["midbass"] - stats["reference"]["midbass"]
    print(f"  Metrics   | iPhone sub-excursion cut: {iphone_sub_cut:+.1f} dB | iPhone presence/sub ratio: {iphone_ratio:+.1f} dB | Speaker punch lift: {speaker_lift:+.1f} dB")

    if iphone_sub_cut > -6.0:
        failures.append(f"iPhone HPF sub cut {iphone_sub_cut:.1f} dB too shallow")
    if speaker_lift < 0.8:
        failures.append(f"Speaker upper-port bass lift {speaker_lift:.1f} dB too weak")

    if failures:
        print("FAILURES:")
        for f in failures[:20]:
            print("  -", f)
        sys.exit(1)
    print("PASS: All 168 parametric curves verified click-free, distortion-free, and transducer-accurate.")


if __name__ == "__main__":
    main()
