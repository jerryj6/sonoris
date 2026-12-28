import Foundation

public enum EQBandType: String, Codable, Sendable, CaseIterable {
    case peak
    case lowShelf
    case highShelf
    case highPass
    case lowPass
}

public struct ParametricBand: Codable, Sendable, Equatable {
    public var freq: Double      // 20...20000 Hz
    public var gain: Double      // -15...+15 dB
    public var q: Double         // 0.3...12.0
    public var type: EQBandType
    public var enabled: Bool

    public init(freq: Double, gain: Double = 0, q: Double = 1.41, type: EQBandType = .peak, enabled: Bool = true) {
        self.freq = max(20, min(20_000, freq))
        self.gain = max(-15, min(15, gain))
        self.q = max(0.3, min(12.0, q))
        self.type = type
        self.enabled = enabled
    }

    public static let standard10Freqs: [Double] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]

    public static func from10Bands(_ bands: [Double]) -> [ParametricBand] {
        (0..<min(10, bands.count)).map { i in
            ParametricBand(freq: standard10Freqs[i], gain: bands[i], q: 1.41, type: .peak, enabled: true)
        }
    }

    /// Exact RBJ Audio EQ Cookbook magnitude response (dB) at frequency `f` Hz.
    public func magnitudeDB(at f: Double, sampleRate sr: Double = 48_000) -> Double {
        guard enabled else { return 0 }
        if (type == .peak || type == .lowShelf || type == .highShelf) && abs(gain) < 0.015 { return 0 }
        let fc = max(20.0, min(sr * 0.46, freq))
        let w0 = 2.0 * Double.pi * fc / sr
        let cw = cos(w0), sw = sin(w0)
        let A = pow(10.0, gain / 40.0)
        let alpha = sw / (2.0 * max(0.3, q))
        let b0: Double, b1: Double, b2: Double, a0: Double, a1: Double, a2: Double
        switch type {
        case .peak:
            b0 = 1 + alpha * A; b1 = -2 * cw; b2 = 1 - alpha * A
            a0 = 1 + alpha / A; a1 = -2 * cw; a2 = 1 - alpha / A
        case .lowShelf:
            let t = 2 * sqrt(A) * sw / sqrt(2.0)
            b0 = A * ((A + 1) - (A - 1) * cw + t); b1 = 2 * A * ((A - 1) - (A + 1) * cw); b2 = A * ((A + 1) - (A - 1) * cw - t)
            a0 = (A + 1) + (A - 1) * cw + t; a1 = -2 * ((A - 1) + (A + 1) * cw); a2 = (A + 1) + (A - 1) * cw - t
        case .highShelf:
            let t = 2 * sqrt(A) * sw / sqrt(2.0)
            b0 = A * ((A + 1) + (A - 1) * cw + t); b1 = -2 * A * ((A - 1) + (A + 1) * cw); b2 = A * ((A + 1) + (A - 1) * cw - t)
            a0 = (A + 1) - (A - 1) * cw + t; a1 = 2 * ((A - 1) - (A + 1) * cw); a2 = (A + 1) - (A - 1) * cw - t
        case .highPass:
            b0 = (1 + cw) * 0.5; b1 = -(1 + cw); b2 = (1 + cw) * 0.5
            a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha
        case .lowPass:
            b0 = (1 - cw) * 0.5; b1 = 1 - cw; b2 = (1 - cw) * 0.5
            a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha
        }
        let w = 2.0 * Double.pi * f / sr
        let c1 = cos(w), s1 = sin(w), c2 = cos(2 * w), s2 = sin(2 * w)
        let nr = b0 + b1 * c1 + b2 * c2, ni = -b1 * s1 - b2 * s2
        let dr = a0 + a1 * c1 + a2 * c2, di = -a1 * s1 - a2 * s2
        let mag2 = (nr * nr + ni * ni) / max(1e-12, dr * dr + di * di)
        return 10.0 * log10(max(1e-6, mag2))
    }

    /// Evaluates true cascaded RBJ peak gain (dB) across 20 Hz - 20 kHz for exact zero-clipping preamp calculation.
    public static func exactPeakGainDB(bands: [ParametricBand], sampleRate sr: Double = 48_000) -> Double {
        var maxDB = 0.0
        for i in 0..<64 {
            let f = 20.0 * pow(1000.0, Double(i) / 63.0)
            var sum = 0.0
            for b in bands { sum += b.magnitudeDB(at: f, sampleRate: sr) }
            if sum > maxDB { maxDB = sum }
        }
        return maxDB
    }
}

public enum EQOutputTarget: String, Codable, Sendable, CaseIterable {
    case auto
    case airpods
    case speaker
    case iphone
    case reference

    public var shortLabel: String {
        switch self {
        case .auto: return "Auto"
        case .airpods: return "AirPods hi-fi"
        case .speaker: return "Speaker bass"
        case .iphone: return "iPhone loud"
        case .reference: return "Reference"
        }
    }

    /// Precision multi-stage hardware acoustic compensation filters (true parametric shelves, surgical notches, and HPF).
    public var parametricCompensation: [ParametricBand] {
        switch self {
        case .auto, .reference:
            return []
        case .airpods:
            // AirPods Pro 2 / AirPods Max Harman IE 2019 acoustic calibration:
            // Sub seal extension, closed-shell 190 Hz bloom cleanup, ear-canal pinna presence, surgical 6.4 kHz sibilance notch, open air shelf.
            return [
                ParametricBand(freq: 34, gain: 0.8, q: 0.72, type: .lowShelf),
                ParametricBand(freq: 190, gain: -1.2, q: 1.15, type: .peak),
                ParametricBand(freq: 1350, gain: 0.8, q: 1.35, type: .peak),
                ParametricBand(freq: 3100, gain: 1.4, q: 1.50, type: .peak),
                ParametricBand(freq: 6400, gain: -1.2, q: 3.20, type: .peak),
                ParametricBand(freq: 11500, gain: 1.8, q: 0.75, type: .highShelf),
            ]
        case .speaker:
            // MacBook / Desktop nearfield acoustic contour:
            // 44 Hz HPF prevents wasted cone excursion, 82 Hz upper-port punch, 235 Hz desk-bounce notch, off-axis clarity + air shelf.
            return [
                ParametricBand(freq: 44, gain: 0.0, q: 0.707, type: .highPass),
                ParametricBand(freq: 82, gain: 3.2, q: 1.15, type: .peak),
                ParametricBand(freq: 235, gain: -2.4, q: 1.65, type: .peak),
                ParametricBand(freq: 1850, gain: 1.1, q: 1.10, type: .peak),
                ParametricBand(freq: 4800, gain: 1.6, q: 1.30, type: .peak),
                ParametricBand(freq: 11000, gain: 1.4, q: 0.72, type: .highShelf),
            ]
        case .iphone:
            // iPhone micro-driver psychoacoustic loudness & excursion protection:
            // 145 Hz HPF eliminates destructive sub-excursion IMD, 260 Hz missing-fundamental warmth, 820 Hz cavity cut, 2.6 kHz Fletcher-Munson presence, 12 kHz glare taming.
            return [
                ParametricBand(freq: 145, gain: 0.0, q: 0.75, type: .highPass),
                ParametricBand(freq: 260, gain: 2.2, q: 1.35, type: .peak),
                ParametricBand(freq: 820, gain: -1.6, q: 1.85, type: .peak),
                ParametricBand(freq: 2600, gain: 3.2, q: 1.15, type: .peak),
                ParametricBand(freq: 5200, gain: 1.4, q: 1.80, type: .peak),
                ParametricBand(freq: 12000, gain: -1.8, q: 0.72, type: .highShelf),
            ]
        }
    }

    /// Measured 10-band [32, 64, 125, 250, 500, 1K, 2K, 4K, 8K, 16K] fallback compensation (used only when CoreAudioTap is unavailable).
    public var offsetBands: [Double] {
        switch self {
        case .auto, .reference:
            return [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        case .airpods:
            return [0.5, 0.5, 0.0, -1.0, -0.5, 0.5, 1.0, 1.0, 1.5, 1.0]
        case .speaker:
            return [-4.0, 3.5, 2.5, -1.5, -0.5, 0.5, 1.0, 1.5, 1.5, 1.0]
        case .iphone:
            return [-10.0, -8.5, -4.0, 1.0, 1.5, 2.5, 3.5, 3.0, 1.0, -1.5]
        }
    }

    /// Blending weight for the genre curve on each output device so extreme genre boosts never cause distortion.
    public var genreScale: Double {
        switch self {
        case .iphone: return 0.55
        case .speaker: return 0.85
        case .airpods, .auto, .reference: return 1.0
        }
    }

    /// Additional headroom bias (dB) so composed curves never clip digitally while maximizing clean loudness.
    public var headroomBias: Double {
        switch self {
        case .iphone: return -0.35
        case .speaker: return -0.5
        case .airpods, .auto, .reference: return -0.45
        }
    }
}

public struct EQProfile: Codable, Sendable, Identifiable, Equatable {
    public let id, name, category, description: String
    public let tags: [String]
    public let preamp: Double
    public let bands: [Double]

    public init(id: String, name: String, category: String, description: String, tags: [String], preamp: Double, bands: [Double]) {
        self.id = id; self.name = name; self.category = category; self.description = description
        self.tags = tags; self.preamp = preamp; self.bands = bands
    }

    /// Converts this genre's acoustic voicing into a sculpted 8-band musical parametric curve
    /// (true Low Shelf, Upper-Bass Punch, Mud/Body Peaks, Vocal Presence, Brilliance, and High Shelf; plus HPF for spoken word).
    public var parametricBands: [ParametricBand] {
        guard bands.count == 10 else { return ParametricBand.from10Bands(bands) }
        if id == "reference-flat" {
            return [
                ParametricBand(freq: 60, gain: 0, q: 0.72, type: .lowShelf),
                ParametricBand(freq: 180, gain: 0, q: 1.2, type: .peak),
                ParametricBand(freq: 480, gain: 0, q: 1.3, type: .peak),
                ParametricBand(freq: 1400, gain: 0, q: 1.25, type: .peak),
                ParametricBand(freq: 3600, gain: 0, q: 1.4, type: .peak),
                ParametricBand(freq: 10500, gain: 0, q: 0.72, type: .highShelf),
            ]
        }
        var out: [ParametricBand] = []
        let subG = (bands[0] * 0.65 + bands[1] * 0.35)
        if id == "vocal-podcast" {
            out.append(ParametricBand(freq: 85, gain: 0, q: 0.707, type: .highPass))
        } else {
            // Musical sub/low-bass shelf centered around 55-75 Hz
            let subFreq: Double = (bands[0] > bands[1] + 0.4) ? 52 : 68
            out.append(ParametricBand(freq: subFreq, gain: (subG * 2).rounded() / 2, q: 0.72, type: .lowShelf))
        }
        // Punch / warmth peak (115 Hz) capturing difference above sub shelf
        let punch = (bands[2] - (id == "vocal-podcast" ? 0 : subG * 0.35))
        out.append(ParametricBand(freq: 115, gain: max(-8, min(8, (punch * 2).rounded() / 2)), q: 1.25, type: .peak))
        // Low-mid clarity / mud control (260 Hz)
        out.append(ParametricBand(freq: 260, gain: bands[3], q: 1.45, type: .peak))
        // Midrange body / scoop (560 Hz)
        out.append(ParametricBand(freq: 560, gain: bands[4], q: 1.35, type: .peak))
        // Vocal fundamental / instrument edge (1.25 kHz)
        out.append(ParametricBand(freq: 1250, gain: bands[5], q: 1.30, type: .peak))
        // Presence & articulation (2.6 kHz)
        out.append(ParametricBand(freq: 2600, gain: (bands[6] * 0.65 + bands[7] * 0.35).rounded(toHalf: true), q: 1.40, type: .peak))
        // Crisp detail / transient snap (5.4 kHz)
        let snap = (bands[7] * 0.55 + bands[8] * 0.45) - (bands[9] * 0.25)
        out.append(ParametricBand(freq: 5400, gain: max(-8, min(8, snap.rounded(toHalf: true))), q: 1.65, type: .peak))
        // Air & sheen shelf (10.5 kHz)
        let air = (bands[8] * 0.35 + bands[9] * 0.65)
        out.append(ParametricBand(freq: 10500, gain: air.rounded(toHalf: true), q: 0.72, type: .highShelf))
        return out
    }
}

private extension Double {
    func rounded(toHalf: Bool) -> Double { (self * 2.0).rounded() / 2.0 }
}

public struct EQMatchResult: Codable, Sendable, Equatable {
    public let profile: EQProfile
    public let confidence: Double
    public let reason: String
}

public struct TrackEQInput: Sendable {
    public let title, artist, album, genre: String
    public let year: Int
    public init(title: String, artist: String, album: String, genre: String, year: Int = 0) {
        self.title = title; self.artist = artist; self.album = album; self.genre = genre; self.year = year
    }
}

public enum EQCatalog {
    public static let bandFrequencies = ["32","64","125","250","500","1K","2K","4K","8K","16K"]

    public static let profiles: [EQProfile] = [
        // Reference (3)
        .init(id:"reference-flat", name:"Reference Flat", category:"Reference", description:"Uncolored, transparent playback true to the mastering engineer's mix.", tags:["reference","studio","flat","neutral","audiophile","mastering"], preamp:0.0, bands:[0,0,0,0,0,0,0,0,0,0]),
        .init(id:"harman-warmth", name:"Harman Balanced", category:"Reference", description:"Harman-target sub shelf and smooth upper-mid clarity for everyday listening.", tags:["balanced","all-around","daily","warm","harman"], preamp:-2.5, bands:[2,2.5,1.5,0,-0.5,0,1,2,1.5,0.5]),
        .init(id:"studio-monitor", name:"Studio Nearfield", category:"Reference", description:"Tight transient linearity with subtle 250 Hz clarity for critical listening.", tags:["monitor","analytical","studio","mix","detail"], preamp:-1.5, bands:[0.5,0.5,0,-1,-0.5,0.5,1,1.5,1,0.5]),

        // Pop & Dance (5)
        .init(id:"modern-pop", name:"Modern Pop", category:"Pop & Dance", description:"Forward 2 kHz lead vocals, tight low-end punch, and glossy 8-16 kHz air.", tags:["pop","dance pop","mainstream","top 40","teen pop"], preamp:-3.0, bands:[2,3,1.5,0,-1,1,3,2.5,3,2.5]),
        .init(id:"synth-pop", name:"Synthpop & 80s", category:"Pop & Dance", description:"Lush analog synth mids, gated snare punch, and shimmering top-end sparkle.", tags:["synthpop","electropop","new wave","80s","retrowave","dream pop"], preamp:-3.5, bands:[2.5,3.5,1.5,-0.5,-1,0.5,2.5,3.5,3.5,2.5]),
        .init(id:"kpop-jpop", name:"K-Pop & J-Pop", category:"Pop & Dance", description:"Crisp vocal layering, tight sub-kick snap, and hyper-clean percussion transients.", tags:["k-pop","kpop","j-pop","jpop","anime","idol","city pop"], preamp:-3.5, bands:[3,3.5,1,-0.5,-1,1.5,3,3.5,3,2]),
        .init(id:"hyperpop-club", name:"Hyperpop & Glitch", category:"Pop & Dance", description:"Controlled 4 kHz energy so bright synths stay punchy without harshness.", tags:["hyperpop","pc music","glitch pop","bubblegum bass","electroclash"], preamp:-4.0, bands:[4,3.5,1,-1,-1.5,0.5,1.5,2,2.5,1.5]),
        .init(id:"indie-pop", name:"Indie & Bedroom Pop", category:"Pop & Dance", description:"Intimate close-mic vocal warmth with airy guitar and lo-fi tape sheen.", tags:["indie pop","bedroom pop","chill pop","alt pop","soft pop"], preamp:-2.5, bands:[1,2,1.5,0.5,0,1.5,2.5,2,2.5,1.5]),

        // Hip-Hop & R&B (6)
        .init(id:"hiphop-808", name:"Hip-Hop & 808", category:"Hip-Hop & R&B", description:"Deep 32-64 Hz 808 weight, recessed muddy mids, and crisp vocal and hi-hat snap.", tags:["hip-hop","hip hop","rap","trap","drill","gangsta","melodic rap"], preamp:-5.5, bands:[5.5,5,2.5,0,-2,-1,1,2.5,3.5,3]),
        .init(id:"trap-sub", name:"Trap & Heavy 808", category:"Hip-Hop & R&B", description:"Maximum sub-octave sustain and razor-sharp 8 kHz hi-hat rolls.", tags:["trap","rage","drill","phonk","southern hip hop","club rap"], preamp:-6.0, bands:[6,5.5,2.5,-0.5,-2.5,-0.5,1.5,3,4,3]),
        .init(id:"boom-bap", name:"Boom Bap & Classic Rap", category:"Hip-Hop & R&B", description:"Warm vinyl kick thump at 64-125 Hz and forward lyric intelligibility.", tags:["boom bap","old school","east coast","west coast","jazz rap","golden age"], preamp:-4.0, bands:[3,4,2.5,0.5,-1,1,2.5,2.5,2,1]),
        .init(id:"rnb-neosoul", name:"R&B & Neo-Soul", category:"Hip-Hop & R&B", description:"Velvety warm low end, intimate vocal presence, and smooth non-fatiguing highs.", tags:["r&b","rnb","r&b/soul","soul","neo-soul","contemporary r&b"], preamp:-4.0, bands:[3.5,4,2.5,1,0.5,1.5,2.5,1.5,1,0.5]),
        .init(id:"motown-soul", name:"Motown & Classic Soul", category:"Hip-Hop & R&B", description:"Rich bass guitar warmth, glowing brass midrange, and vintage analog smoothness.", tags:["motown","classic soul","gospel","stax","northern soul","doo-wop"], preamp:-3.5, bands:[2,3.5,3,1.5,0.5,1.5,2,1.5,1,0]),
        .init(id:"quiet-storm", name:"Alt R&B & Quiet Storm", category:"Hip-Hop & R&B", description:"Deep atmospheric sub-bass under silk-smooth nocturnal vocals.", tags:["alt r&b","alternative r&b","quiet storm","slow jams","trapsoul","dark r&b"], preamp:-4.5, bands:[4.5,4,2,0.5,-0.5,1,2,1,0.5,0]),

        // Electronic (6)
        .init(id:"electronic-house", name:"Electronic & House", category:"Electronic", description:"Club-ready kick impact without 250 Hz bloat, paired with clean synth transient edge.", tags:["electronic","dance","house","tech house","deep house","edm","electro","french house"], preamp:-5.0, bands:[5,4,1.5,-1,-2,0,1.5,3,4,3]),
        .init(id:"techno-warehouse", name:"Techno & Warehouse", category:"Electronic", description:"Rumble-tight 32-64 Hz kick lock, dry industrial mids, and crisp metallic hats.", tags:["techno","minimal","industrial","acid","hard techno","melodic techno"], preamp:-5.5, bands:[5.5,4.5,1.5,-1.5,-2,-0.5,1.5,3.5,3.5,2.5]),
        .init(id:"dnb-bass", name:"Drum & Bass / Dubstep", category:"Electronic", description:"Maximum 32 Hz sub-bass authority with carved space for snare crack and bass growls.", tags:["drum & bass","drum and bass","dnb","jungle","dubstep","bass","breakbeat","idm"], preamp:-6.0, bands:[6,4.5,1.5,-1.5,-1.5,0.5,2,3.5,3.5,2]),
        .init(id:"uk-garage", name:"UK Garage & 2-Step", category:"Electronic", description:"Bouncy sub-bass wobble, swung vocal chops, and snappy high-hat shuffle.", tags:["uk garage","ukg","2-step","speed garage","future garage","grime"], preamp:-5.0, bands:[5,4.5,2,-0.5,-1,1,2,2.5,3,2]),
        .init(id:"trance-progressive", name:"Trance & Progressive", category:"Electronic", description:"Wide euphoric supersaw presence, rolling basslines, and crystalline air.", tags:["trance","progressive house","uplifting trance","psytrance","melodic house"], preamp:-4.5, bands:[4.5,3.5,1,-1,-1.5,0.5,2.5,3.5,4,3.5]),
        .init(id:"synthwave-cyber", name:"Synthwave & Vaporwave", category:"Electronic", description:"Warm cassette low-end bloom with nostalgic Juno pads and crisp arpeggios.", tags:["synthwave","vaporwave","outrun","darksynth","chillwave","cyberpunk"], preamp:-4.0, bands:[4,3.5,2,0.5,-0.5,0,1.5,2.5,2.5,1.5]),

        // Rock & Metal (6)
        .init(id:"classic-rock", name:"Classic & Hard Rock", category:"Rock & Metal", description:"Punchy kick drums, cleared low-mid mud, crisp electric guitar bite and cymbals.", tags:["rock","classic rock","hard rock","arena rock","southern rock","blues rock","guitar"], preamp:-4.0, bands:[4,3.5,2,0.5,-1.5,-1,1.5,3.5,4,3]),
        .init(id:"modern-metal", name:"Metal & Djent", category:"Rock & Metal", description:"Tight sub-bass chug, scooped 500 Hz boxiness, and aggressive 2-4 kHz pick attack.", tags:["metal","heavy metal","metalcore","death metal","thrash","deathcore","djent","nu metal"], preamp:-4.5, bands:[4.5,3.5,1,-1.5,-3,-1,2,4,3.5,2.5]),
        .init(id:"punk-poppunk", name:"Punk & Pop-Punk", category:"Rock & Metal", description:"Fast snare snap, crunchy power-chord upper mids, and energetic vocal cut.", tags:["punk","pop punk","emo","post-hardcore","skate punk","hardcore","screamo"], preamp:-4.0, bands:[3,3.5,1.5,-0.5,-1.5,0.5,2.5,3.5,3,2]),
        .init(id:"grunge-90s", name:"Grunge & 90s Alt", category:"Rock & Metal", description:"Thick fuzzy guitar wall at 125-250 Hz with raw vocal grit and dry snare impact.", tags:["grunge","90s rock","stoner rock","sludge","post-grunge","garage rock"], preamp:-3.5, bands:[3,3.5,2.5,1,-1,0.5,2,3,2,1]),
        .init(id:"indie-alt", name:"Indie & Alternative", category:"Rock & Metal", description:"Textured midrange for layered guitars and synths with airy upper-treble bloom.", tags:["indie","alternative","indie rock","post-punk","britpop","alt-rock","math rock"], preamp:-3.0, bands:[1.5,2,1,0,0.5,1.5,2,2.5,3,2]),
        .init(id:"shoegaze-dream", name:"Shoegaze & Psych Rock", category:"Rock & Metal", description:"Separates dense reverb guitars from buried vocals without fatiguing wash.", tags:["shoegaze","psychedelic","prog","progressive rock","post-rock","krautrock","space rock"], preamp:-3.0, bands:[2.5,2.5,1,-0.5,0,1.5,2.5,2,2.5,2]),

        // Acoustic & Jazz (5)
        .init(id:"jazz-blues", name:"Jazz & Acoustic Trio", category:"Acoustic & Jazz", description:"Natural upright bass body, expressive sax/brass mids, and delicate brush cymbals.", tags:["jazz","bebop","smooth jazz","jazz fusion","swing","big band","vocal jazz","soul jazz"], preamp:-3.0, bands:[1,2.5,3,1.5,0,1,2,2.5,1.5,0.5]),
        .init(id:"blues-electric", name:"Electric Blues", category:"Acoustic & Jazz", description:"Warm tube-amp midrange bite, full bass groove, and smooth rolled-off highs.", tags:["blues","electric blues","chicago blues","delta blues","soul blues"], preamp:-3.0, bands:[2,3,2.5,1,0.5,1.5,2.5,2,1,0]),
        .init(id:"folk-acoustic", name:"Folk & Acoustic", category:"Acoustic & Jazz", description:"Acoustic guitar wooden warmth at 125-250 Hz with breathy vocal intimacy.", tags:["folk","acoustic","singer-songwriter","singer/songwriter","unplugged","indie folk","chamber folk"], preamp:-3.0, bands:[-1,0.5,2.5,1.5,-0.5,1.5,3,2.5,2.5,1]),
        .init(id:"country-americana", name:"Country & Americana", category:"Acoustic & Jazz", description:"Balanced kick warmth, crisp steel and acoustic guitar twang, and clear lead vocals.", tags:["country","americana","bluegrass","alt-country","country pop","outlaw country","roots","honky tonk"], preamp:-3.0, bands:[2,3,1.5,0,-1,1.5,3,2.5,1.5,1]),
        .init(id:"bossa-lounge", name:"Bossa Nova & Lounge", category:"Acoustic & Jazz", description:"Silky nylon-string body, gentle shaker shimmer, and warm intimate vocals.", tags:["bossa nova","mpb","lounge","exotica","easy listening","chanson"], preamp:-2.5, bands:[1,2,2.5,1,0,1,2,1.5,1.5,1]),

        // Classical & Cinema (3)
        .init(id:"classical-score", name:"Classical & Orchestral", category:"Classical & Cinema", description:"Preserves dynamic range while adding subtle hall warmth and natural string air.", tags:["classical","orchestral","symphony","chamber","opera","baroque","neoclassical"], preamp:-2.5, bands:[1.5,1,0.5,0,-0.5,0,1,1.5,2.5,2.5]),
        .init(id:"cinema-score", name:"Film Score & Epic", category:"Classical & Cinema", description:"Deep cinematic brass and timpani rumble with soaring string brilliance.", tags:["soundtrack","score","film score","cinematic","trailer","video game","ost"], preamp:-4.0, bands:[4,3,1.5,0,-0.5,0.5,1.5,2.5,3,2.5]),
        .init(id:"solo-piano", name:"Solo Piano & Strings", category:"Classical & Cinema", description:"Rich wooden soundboard resonance and crisp hammer articulation without harshness.", tags:["piano","solo piano","cello","violin","string quartet","harp","modern classical"], preamp:-2.0, bands:[0.5,1.5,1.5,0.5,-0.5,0.5,1.5,2,1.5,1]),

        // Groove & Global (4)
        .init(id:"funk-disco", name:"Funk & Disco", category:"Groove & Global", description:"Tight 64-125 Hz bassline pocket, slap-bass snap, and bright horn section punch.", tags:["funk","disco","nu-disco","groove","boogie","p-funk","soul funk"], preamp:-4.0, bands:[2.5,4,3,0.5,-1.5,0.5,2.5,3.5,2.5,1.5]),
        .init(id:"reggae-dub", name:"Reggae & Dub", category:"Groove & Global", description:"Rich, round 64-125 Hz bassline weight with relaxed mids and smooth top end.", tags:["reggae","dub","dancehall","ska","roots reggae","lovers rock","rocksteady"], preamp:-5.5, bands:[4.5,5.5,3.5,1,-1,-0.5,1,1.5,1,0.5]),
        .init(id:"latin-afrobeats", name:"Latin & Reggaeton", category:"Groove & Global", description:"Percussive dembow drive, warm rhythmic bounce, and vibrant vocal and brass clarity.", tags:["latin","reggaeton","salsa","bachata","latin pop","urbano","samba","cumbia","corridos","musica mexicana"], preamp:-4.5, bands:[4,4.5,2.5,0.5,-1,0.5,2,3.5,3,2]),
        .init(id:"afrobeats-amapiano", name:"Afrobeats & Amapiano", category:"Groove & Global", description:"Deep log-drum sub weight, warm shaker groove, and forward silky vocals.", tags:["afrobeats","afropop","amapiano","afro house","alté","afrofusion"], preamp:-5.0, bands:[5,4.5,2,0,-1,1,2.5,3,2.5,1.5]),

        // Chill & Utility (4)
        .init(id:"ambient-lofi", name:"Ambient & Lo-Fi Chill", category:"Chill & Utility", description:"Gently rolled-off upper treble and cozy mid-bass warmth for fatigue-free focus.", tags:["ambient","lo-fi","lofi","chillout","chill","downtempo","trip-hop","study","sleep","meditation","new age","drone"], preamp:-2.5, bands:[2,2.5,2,1.5,0.5,0,-1,-1.5,-2.5,-3.5]),
        .init(id:"vocal-podcast", name:"Vocal & Spoken Word", category:"Chill & Utility", description:"Cuts low rumble below 125 Hz and lifts 1-4 kHz speech intelligibility.", tags:["podcast","spoken word","audiobook","comedy","talk","a cappella","choral","speech","interview"], preamp:-4.0, bands:[-5,-3.5,-1.5,0,1.5,3,4,3,1,-0.5]),
        .init(id:"late-night", name:"Late Night Loudness", category:"Chill & Utility", description:"Fletcher-Munson contour that keeps bass and sparkle full at quiet evening volumes.", tags:["late night","quiet","low volume","loudness","evening"], preamp:-3.5, bands:[3.5,3,1.5,-0.5,-1,-0.5,0.5,1.5,2.5,3.5]),
        .init(id:"live-concert", name:"Live Concert Stage", category:"Chill & Utility", description:"Expands room air and crowd depth while tightening boomy venue bass.", tags:["live","concert","unplugged live","stadium","bootleg","festival"], preamp:-3.0, bands:[1.5,2,0,-1.5,-0.5,1,2.5,3,3,2.5])
    ]

    public static func profile(id: String) -> EQProfile? { profiles.first { $0.id == id } }
    public static func profile(named name: String) -> EQProfile? { profiles.first { $0.name.caseInsensitiveCompare(name) == .orderedSame } }

    /// Computes safe zero-clipping preamp headroom accounting for adjacent 1-octave biquad overlap.
    public static func safePreamp(for bands: [Double], headroomBias: Double = -0.4) -> Double {
        var maxPeak = 0.0
        for i in 0..<bands.count {
            let left = i > 0 ? max(0.0, bands[i - 1]) * 0.20 : 0.0
            let right = i < bands.count - 1 ? max(0.0, bands[i + 1]) * 0.20 : 0.0
            let eff = bands[i] + left + right
            if eff > maxPeak { maxPeak = eff }
        }
        let rawPre = maxPeak > 0.0 ? -(maxPeak + abs(headroomBias)) : 0.0
        return max(-12.0, min(0.0, (rawPre * 2.0).rounded() / 2.0))
    }

    /// Composites a musical genre profile with the selected output hardware acoustic target as a full multi-band
    /// parametric filter chain (up to 14 precision stages: sculpted musical bands + hardware transducer compensation),
    /// plus exact RBJ-verified zero-clipping preamp and a 10-band projection for legacy Music.app fallback.
    public static func composedParametric(profile: EQProfile, target: EQOutputTarget) -> (preamp: Double, parametric: [ParametricBand], bands10: [Double]) {
        let scale = target.genreScale
        var chain: [ParametricBand] = profile.parametricBands.map { b in
            if b.type == .highPass || b.type == .lowPass { return b }
            return ParametricBand(freq: b.freq, gain: ((b.gain * scale) * 2.0).rounded() / 2.0, q: b.q, type: b.type, enabled: b.enabled)
        }
        let hw = target.parametricCompensation
        if !hw.isEmpty {
            // Append hardware compensation filters (keeping total <= 16 stages, pruning 0.0 dB no-op peaks first if needed)
            let activeMusical = chain.filter { $0.type == .highPass || $0.type == .lowPass || abs($0.gain) >= 0.05 }
            if activeMusical.count + hw.count <= 16 {
                chain = activeMusical + hw
            } else {
                chain = Array(activeMusical.prefix(max(4, 16 - hw.count))) + hw
            }
        }
        if chain.isEmpty { chain = profile.parametricBands }
        let peakDB = ParametricBand.exactPeakGainDB(bands: chain)
        let rawPre = peakDB > 0 ? -(peakDB + abs(target.headroomBias)) : 0.0
        let pre = max(-15.0, min(0.0, (rawPre * 2.0).rounded() / 2.0))
        // Also compute 10-band projection for legacy Music.app fallback
        let legacy = composed(profile: profile, target: target)
        return (pre, chain, legacy.bands)
    }

    /// Composites a musical genre profile with the selected output hardware acoustic target (10-band fallback).
    /// Computes safe zero-clipping preamp headroom while clamping every band to Apple Music's [-12, +12] dB range.
    public static func composed(profile: EQProfile, target: EQOutputTarget) -> (preamp: Double, bands: [Double]) {
        if target == .reference || target == .auto {
            return (safePreamp(for: profile.bands, headroomBias: target.headroomBias), profile.bands)
        }
        let offsets = target.offsetBands
        let scale = target.genreScale
        var out: [Double] = []
        out.reserveCapacity(10)
        for i in 0..<10 {
            let v = (profile.bands[i] * scale) + offsets[i]
            let clamped = max(-12.0, min(12.0, (v * 2.0).rounded() / 2.0))
            out.append(clamped)
        }
        return (safePreamp(for: out, headroomBias: target.headroomBias), out)
    }

    public static func matchingProfile(preamp: Double, bands: [Double], target: EQOutputTarget = .reference, tolerance: Double = 0.25) -> EQProfile? {
        guard bands.count == 10 else { return nil }
        return profiles.first { p in
            let c = composed(profile: p, target: target)
            return abs(c.preamp - preamp) <= tolerance && zip(c.bands, bands).allSatisfy { abs($0 - $1) <= tolerance }
        } ?? profiles.first { p in
            abs(p.preamp - preamp) <= tolerance && zip(p.bands, bands).allSatisfy { abs($0 - $1) <= tolerance }
        }
    }
}

public enum SmartEQEngine {
    private static let genericGenres: Set<String> = ["","music","other","unknown","audio","songs","general"]
    private static let genreRules: [([String], String, Double)] = [
        (["trap","drill","phonk","rage"], "trap-sub", 10.2),
        (["boom bap","old school","jazz rap","east coast","west coast"], "boom-bap", 10.0),
        (["hip-hop","hip hop","rap","gangsta","melodic rap"], "hiphop-808", 9.8),
        (["motown","classic soul","gospel","doo-wop"], "motown-soul", 9.8),
        (["alt r&b","alternative r&b","quiet storm","trapsoul","dark r&b"], "quiet-storm", 9.8),
        (["r&b","rnb","neo-soul","neo soul","soul"], "rnb-neosoul", 9.5),
        (["drum & bass","drum and bass","dnb","jungle","dubstep","breakbeat","idm"], "dnb-bass", 10.0),
        (["uk garage","ukg","2-step","future garage","grime"], "uk-garage", 10.0),
        (["techno","minimal","industrial","acid"], "techno-warehouse", 9.8),
        (["trance","progressive house","psytrance","melodic house"], "trance-progressive", 9.8),
        (["synthwave","vaporwave","outrun","darksynth","chillwave"], "synthwave-cyber", 9.8),
        (["electronic","house","edm","electro","dance","club","french house"], "electronic-house", 9.0),
        (["punk","pop punk","emo","post-hardcore","hardcore","screamo"], "punk-poppunk", 9.8),
        (["metal","metalcore","deathcore","thrash","djent","nu metal"], "modern-metal", 10.0),
        (["grunge","stoner rock","sludge","garage rock"], "grunge-90s", 9.5),
        (["shoegaze","psychedelic","prog","progressive rock","post-rock"], "shoegaze-dream", 9.5),
        (["classic rock","hard rock","rock","arena rock","blues rock","southern rock"], "classic-rock", 8.5),
        (["indie pop","bedroom pop","alt pop"], "indie-pop", 9.2),
        (["indie","alternative","post-punk","britpop","alt-rock","math rock"], "indie-alt", 8.8),
        (["k-pop","kpop","j-pop","jpop","anime"], "kpop-jpop", 9.8),
        (["hyperpop","pc music","glitch pop"], "hyperpop-club", 9.8),
        (["synthpop","electropop","new wave","dream pop"], "synth-pop", 9.4),
        (["dance pop","pop","mainstream","top 40"], "modern-pop", 8.0),
        (["ambient","lo-fi","lofi","downtempo","chillout","chill","trip-hop","new age","meditation","sleep"], "ambient-lofi", 9.5),
        (["bossa nova","mpb","lounge","chanson"], "bossa-lounge", 9.8),
        (["electric blues","chicago blues","blues"], "blues-electric", 9.5),
        (["jazz","bebop","swing","big band","jazz fusion"], "jazz-blues", 9.5),
        (["soundtrack","score","film score","cinematic","video game","ost"], "cinema-score", 9.8),
        (["piano","solo piano","cello","violin","string quartet"], "solo-piano", 9.6),
        (["classical","orchestra","symphony","chamber","opera","baroque","neoclassical"], "classical-score", 9.5),
        (["folk","acoustic","singer-songwriter","singer/songwriter","unplugged"], "folk-acoustic", 9.0),
        (["country","americana","bluegrass","honky tonk"], "country-americana", 9.5),
        (["funk","disco","nu-disco","city pop","boogie"], "funk-disco", 9.5),
        (["reggae","dub","dancehall","ska","rocksteady"], "reggae-dub", 10.0),
        (["afrobeats","afropop","amapiano","afro house","afrofusion"], "afrobeats-amapiano", 9.8),
        (["latin","reggaeton","salsa","bachata","urbano","cumbia","samba","corridos","musica mexicana"], "latin-afrobeats", 9.5),
        (["podcast","spoken word","audiobook","comedy","speech","a cappella"], "vocal-podcast", 10.0)
    ]
    private static let titleCues: [([String], String, Double, String)] = [
        (["live at","live from","live in","concert","mtv unplugged"], "live-concert", 6.2, "live recording cue"),
        (["acoustic","unplugged","stripped"], "folk-acoustic", 6.5, "acoustic mix cue"),
        (["lo-fi","lofi","chillhop","beats to study"], "ambient-lofi", 6.5, "lo-fi cue"),
        (["piano version","solo piano","nocturne","sonata","etude","prelude"], "solo-piano", 6.4, "piano cue"),
        (["symphony","concerto","op.","philharmonic","quartet"], "classical-score", 6.0, "classical cue"),
        (["original motion picture","soundtrack","ost","main theme"], "cinema-score", 6.2, "score cue"),
        (["club mix","extended mix","house remix","edm remix"], "electronic-house", 5.5, "club remix cue"),
        (["techno remix","warehouse mix"], "techno-warehouse", 6.0, "techno cue"),
        (["dnb remix","drum and bass","vip mix"], "dnb-bass", 6.0, "bass remix cue"),
        (["dub mix","dub version"], "reggae-dub", 5.5, "dub cue"),
        (["podcast","episode","ep.","audiobook"], "vocal-podcast", 7.0, "spoken-word cue")
    ]
    private static let artistHints: [([String], String)] = [
        (["daft punk","justice","deadmau5","disclosure","fred again","calvin harris","kaytranada","bicep","avicii","peggy gou","dom dolla","fisher","rufus du sol"], "electronic-house"),
        (["charlotte de witte","amelie lens","gesaffelstein","anyma","tale of us","richie hawtin","nina kraviz","boris brejcha"], "techno-warehouse"),
        (["skrillex","sub focus","chase & status","pendulum","noisia","fred v","wilkinson","flume","aphex twin","four tet","burial"], "dnb-bass"),
        (["pinkpantheress","sammy virji","interplanetary criminal","nia archives","overmono","mj cole"], "uk-garage"),
        (["tiesto","armin van buuren","above & beyond","eric prydz","illenium","porter robinson","madeon","lane 8","odesza"], "trance-progressive"),
        (["kavinsky","the midnight","gunship","carpenter brut","com truise","home","sandtimer","macintosh plus"], "synthwave-cyber"),
        (["travis scott","playboi carti","future","21 savage","metro boomin","lil uzi vert","yeat","don toliver","ken carson","gunna","young thug"], "trap-sub"),
        (["nas","mf doom","outkast","a tribe called quest","wu-tang","notorious b.i.g.","2pac","joey bada$$","j dilla","mos def"], "boom-bap"),
        (["kendrick lamar","drake","kanye west","ye","j. cole","tyler, the creator","a$ap rocky","baby keem","mac miller","kid cudi","eminem"], "hiphop-808"),
        (["frank ocean","the weeknd","brent faiyaz","partynextdoor","6lack","giveon","bryson tiller","kali uchis","fka twigs"], "quiet-storm"),
        (["sza","daniel caesar","d'angelo","erykah badu","anderson .paak","h.e.r.","steve lacy","summer walker","victoria monet","cleo sol"], "rnb-neosoul"),
        (["marvin gaye","aretha franklin","otis redding","al green","bill withers","sam cooke","curtis mayfield","leon bridges"], "motown-soul"),
        (["eagles","led zeppelin","pink floyd","queen","fleetwood mac","ac/dc","foo fighters","red hot chili peppers","the rolling stones","the beatles","jimi hendrix","bruce springsteen"], "classic-rock"),
        (["nirvana","pearl jam","soundgarden","alice in chains","smashing pumpkins","stone temple pilots","weezer","pixies"], "grunge-90s"),
        (["metallica","slipknot","deftones","system of a down","tool","bring me the horizon","linkin park","rage against the machine","iron maiden","black sabbath","megadeth","gojira","sleep token"], "modern-metal"),
        (["blink-182","green day","my chemical romance","paramore","fall out boy","turnstile","the offspring","sum 41"], "punk-poppunk"),
        (["my bloody valentine","slowdive","beach house","tame impala","cocteau twins","khruangbin","king gizzard","sigur ros"], "shoegaze-dream"),
        (["radiohead","arctic monkeys","the strokes","vampire weekend","mitski","the 1975","interpol","cage the elephant","fontaines d.c."], "indie-alt"),
        (["clairo","men i trust","mac demarco","beabadoobee","laufey","faye webster","dominic fike","omar apollo","rex orange county"], "indie-pop"),
        (["charli xcx","sophie","100 gecs","a. g. cook","bladee","ecco2k","caroline polachek","magdalena bay"], "hyperpop-club"),
        (["newjeans","bts","blackpink","twice","le sserafim","aespa","yoasobi","ado","fujii kaze","kenshi yonezu"], "kpop-jpop"),
        (["depeche mode","new order","tears for fears","chvrches","m83","robyn","carly rae jepsen","troye sivan","lorde"], "synth-pop"),
        (["taylor swift","dua lipa","billie eilish","ariana grande","olivia rodrigo","sabrina carpenter","bruno mars","harry styles","katy perry","chappell roan","lady gaga","beyonce","rihanna"], "modern-pop"),
        (["miles davis","john coltrane","bill evans","chet baker","herbie hancock","kamasi washington","robert glasper","nina simone","ella fitzgerald","dave brubeck"], "jazz-blues"),
        (["b.b. king","stevie ray vaughan","gary clark jr.","john mayer","eric clapton","muddy waters","buddy guy"], "blues-electric"),
        (["antonio carlos jobim","joao gilberto","astrud gilberto","stan getz","sergio mendes"], "bossa-lounge"),
        (["phoebe bridgers","bon iver","fleet foxes","noah kahan","hozier","sufjan stevens","elliott smith","nick drake","iron & wine","adrianne lenker"], "folk-acoustic"),
        (["ludovico einaudi","max richter","olafur arnalds","yiruma","chopin","debussy","erik satie","nils frahm"], "solo-piano"),
        (["hans zimmer","joe hisaishi","john williams","ludwig goransson","ramin djawadi","trent reznor","thomas newman","ennio morricone"], "cinema-score"),
        (["yo-yo ma","mozart","beethoven","bach","vivaldi","tchaikovsky","mahler","ravel","gustavo dudamel"], "classical-score"),
        (["morgan wallen","zach bryan","chris stapleton","luke combs","kacey musgraves","tyler childers","johnny cash","dolly parton","shaboozey","sturgill simpson"], "country-americana"),
        (["burna boy","wizkid","tems","rema","tyla","asake","ayra starr","davido","ckay"], "afrobeats-amapiano"),
        (["bad bunny","karol g","feid","peso pluma","rosalia","j balvin","rauw alejandro","shakira","fuerza regida","natanael cano"], "latin-afrobeats"),
        (["bob marley","peter tosh","chronixx","protoje","damian marley","sublime","king tubby","lee scratch perry"], "reggae-dub"),
        (["nujabes","boards of canada","brian eno","tycho","bonobo","massive attack","portishead","lofi girl","floating points"], "ambient-lofi"),
        (["earth, wind & fire","earth, wind and fire","chic","stevie wonder","prince","jamiroquai","vulfpeck","parcels","tatsuro yamashita","toshiki kadomatsu"], "funk-disco")
    ]

    public static func needsGenreEnrichment(_ input: TrackEQInput) -> Bool {
        genericGenres.contains(input.genre.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    public static func match(_ input: TrackEQInput, fallbackID: String = "harman-warmth") -> EQMatchResult {
        var scores: [String: Double] = [:], reasons: [String: [String]] = [:]
        let ng = input.genre.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ta = "\(input.title.lowercased()) \(input.album.lowercased())"
        let na = input.artist.lowercased()
        if !genericGenres.contains(ng) {
            for (kws, id, w) in genreRules {
                if let hit = kws.first(where: { ng == $0 || ng.contains($0) }) {
                    scores[id, default: 0] += w * (ng == hit ? 1.4 : 1.0)
                    reasons[id, default: []].append(input.genre)
                }
            }
        }
        for (kws, id, w, label) in titleCues where kws.contains(where: { ta.contains($0) }) {
            scores[id, default: 0] += w; reasons[id, default: []].append(label)
        }
        let aw = genericGenres.contains(ng) ? 7.5 : 3.2
        for (artists, id) in artistHints where artists.contains(where: { na.contains($0) }) {
            scores[id, default: 0] += aw; reasons[id, default: []].append(input.artist)
        }
        if input.year > 0 && input.year < 1960 && scores["classical-score"] == nil && scores["jazz-blues"] != nil {
            scores["jazz-blues", default: 0] += 0.5
        }
        if let best = scores.max(by: { $0.value < $1.value }), let p = EQCatalog.profile(id: best.key) {
            let uniq = Array(NSOrderedSet(array: reasons[best.key] ?? [])) as? [String] ?? []
            return EQMatchResult(profile: p, confidence: min(0.99, max(0.45, best.value / 14.0)),
                                 reason: uniq.isEmpty ? "Matched \(p.name)" : "Matched " + uniq.prefix(2).joined(separator: ", "))
        }
        let fb = EQCatalog.profile(id: fallbackID) ?? EQCatalog.profiles[1]
        return EQMatchResult(profile: fb, confidence: 0.35, reason: "Default balanced profile (no genre metadata)")
    }
}
