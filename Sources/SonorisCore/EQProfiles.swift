import Foundation

public struct EQProfile: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let category: String
    public let description: String
    public let tags: [String]
    public let preamp: Double
    public let bands: [Double] // 10 bands: 32, 64, 125, 250, 500, 1K, 2K, 4K, 8K, 16K Hz

    public init(id: String, name: String, category: String, description: String,
                tags: [String], preamp: Double, bands: [Double]) {
        self.id = id
        self.name = name
        self.category = category
        self.description = description
        self.tags = tags
        self.preamp = preamp
        self.bands = bands
    }
}

public struct EQMatchResult: Codable, Sendable, Equatable {
    public let profile: EQProfile
    public let confidence: Double
    public let reason: String
}

public struct TrackEQInput: Sendable {
    public let title: String
    public let artist: String
    public let album: String
    public let genre: String
    public let year: Int

    public init(title: String, artist: String, album: String, genre: String, year: Int = 0) {
        self.title = title
        self.artist = artist
        self.album = album
        self.genre = genre
        self.year = year
    }
}

public enum EQCatalog {
    public static let bandFrequencies = ["32", "64", "125", "250", "500", "1K", "2K", "4K", "8K", "16K"]

    /// 22 curated, non-redundant 10-band EQ curves spanning studio reference,
    /// diverse musical genres, spoken word, and listening environments.
    /// Every curve enforces zero-clipping headroom (preamp <= -max(0, maxBand))
    /// and smooth octave-to-octave transitions (<= 3.0 dB step).
    public static let profiles: [EQProfile] = [
        EQProfile(
            id: "reference-flat",
            name: "Reference Flat",
            category: "Reference",
            description: "Uncolored, transparent playback true to the mastering engineer's mix.",
            tags: ["reference", "studio", "flat", "neutral", "audiophile", "mastering"],
            preamp: 0.0,
            bands: [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]
        ),
        EQProfile(
            id: "harman-warmth",
            name: "Harman Balanced",
            category: "Reference",
            description: "Subtle Harman-inspired sub shelf and upper-mid clarity for everyday listening.",
            tags: ["balanced", "all-around", "daily", "warm", "harman"],
            preamp: -2.5,
            bands: [2.0, 2.5, 1.5, 0.0, -0.5, 0.0, 1.0, 2.0, 1.5, 0.5]
        ),
        EQProfile(
            id: "classic-rock",
            name: "Classic & Hard Rock",
            category: "Rock & Metal",
            description: "Punchy kick drums, cleared low-mid mud, crisp electric guitar bite and cymbals.",
            tags: ["rock", "classic rock", "hard rock", "grunge", "arena rock", "southern rock", "psychedelic", "garage", "prog", "progressive rock", "blues rock", "guitar"],
            preamp: -4.0,
            bands: [4.0, 3.5, 2.0, 0.5, -1.5, -1.0, 1.5, 3.5, 4.0, 3.0]
        ),
        EQProfile(
            id: "modern-metal",
            name: "Metal & Punk",
            category: "Rock & Metal",
            description: "Tight sub-bass chug, scooped 500 Hz boxiness, and aggressive 2–4 kHz pick attack.",
            tags: ["metal", "heavy metal", "metalcore", "death metal", "thrash", "hardcore", "punk", "pop punk", "emo", "nu metal", "post-hardcore", "djent"],
            preamp: -4.5,
            bands: [4.5, 3.5, 1.0, -1.5, -3.0, -1.0, 2.0, 4.0, 3.5, 2.5]
        ),
        EQProfile(
            id: "indie-alt",
            name: "Indie & Alternative",
            category: "Rock & Metal",
            description: "Textured midrange for layered guitars and synths with airy upper-treble bloom.",
            tags: ["indie", "alternative", "indie rock", "indie pop", "shoegaze", "dream pop", "post-punk", "britpop", "alt-rock", "lo-fi rock", "bedroom pop"],
            preamp: -3.0,
            bands: [1.5, 2.0, 1.0, 0.0, 0.5, 1.5, 2.0, 2.5, 3.0, 2.0]
        ),
        EQProfile(
            id: "modern-pop",
            name: "Modern Pop",
            category: "Pop & Dance",
            description: "Forward 2 kHz lead vocals, tight low-end punch, and glossy 8–16 kHz air.",
            tags: ["pop", "dance pop", "synthpop", "electropop", "k-pop", "j-pop", "teen pop", "mainstream", "top 40", "hyperpop"],
            preamp: -3.0,
            bands: [2.0, 3.0, 1.5, 0.0, -1.0, 1.0, 3.0, 2.5, 3.0, 2.5]
        ),
        EQProfile(
            id: "hiphop-808",
            name: "Hip-Hop & 808",
            category: "Hip-Hop & R&B",
            description: "Deep 32–64 Hz 808 weight, recessed muddy mids, and crisp vocal and hi-hat snap.",
            tags: ["hip-hop", "hip hop", "rap", "trap", "drill", "boom bap", "west coast", "east coast", "melodic rap", "gangsta"],
            preamp: -5.5,
            bands: [5.5, 5.0, 2.5, 0.0, -2.0, -1.0, 1.0, 2.5, 3.5, 3.0]
        ),
        EQProfile(
            id: "rnb-neosoul",
            name: "R&B & Neo-Soul",
            category: "Hip-Hop & R&B",
            description: "Velvety warm low end, intimate vocal presence, and smooth non-fatiguing highs.",
            tags: ["r&b", "rnb", "r&b/soul", "soul", "neo-soul", "motown", "contemporary r&b", "quiet storm", "gospel"],
            preamp: -4.0,
            bands: [3.5, 4.0, 2.5, 1.0, 0.5, 1.5, 2.5, 1.5, 1.0, 0.5]
        ),
        EQProfile(
            id: "electronic-house",
            name: "Electronic & House",
            category: "Electronic",
            description: "Club-ready kick impact without 250 Hz bloat, paired with clean synth transient edge.",
            tags: ["electronic", "dance", "house", "tech house", "deep house", "techno", "trance", "edm", "electro", "synthwave", "french house", "nu-disco"],
            preamp: -5.0,
            bands: [5.0, 4.0, 1.5, -1.0, -2.0, 0.0, 1.5, 3.0, 4.0, 3.0]
        ),
        EQProfile(
            id: "dnb-bass",
            name: "Drum & Bass / Dubstep",
            category: "Electronic",
            description: "Maximum 32 Hz sub-bass authority with carved space for snare crack and bass growls.",
            tags: ["drum & bass", "drum and bass", "dnb", "jungle", "dubstep", "bass", "uk garage", "breakbeat", "glitch", "idm", "trap edm"],
            preamp: -6.0,
            bands: [6.0, 4.5, 1.5, -1.5, -1.5, 0.5, 2.0, 3.5, 3.5, 2.0]
        ),
        EQProfile(
            id: "ambient-lofi",
            name: "Ambient & Lo-Fi Chill",
            category: "Chill & Focus",
            description: "Gently rolled-off upper treble and cozy mid-bass warmth for fatigue-free focus.",
            tags: ["ambient", "lo-fi", "lofi", "chillout", "chill", "downtempo", "trip-hop", "study", "sleep", "meditation", "new age", "drone"],
            preamp: -2.5,
            bands: [2.0, 2.5, 2.0, 1.5, 0.5, 0.0, -1.0, -1.5, -2.5, -3.5]
        ),
        EQProfile(
            id: "jazz-blues",
            name: "Jazz & Blues",
            category: "Acoustic & Jazz",
            description: "Natural upright bass body, expressive sax/brass mids, and delicate brush cymbals.",
            tags: ["jazz", "blues", "bebop", "smooth jazz", "bossa nova", "jazz fusion", "swing", "big band", "vocal jazz", "soul jazz"],
            preamp: -3.0,
            bands: [1.0, 2.5, 3.0, 1.5, 0.0, 1.0, 2.0, 2.5, 1.5, 0.5]
        ),
        EQProfile(
            id: "classical-score",
            name: "Classical & Orchestral",
            category: "Acoustic & Jazz",
            description: "Preserves dynamic range while adding subtle hall warmth and natural string air.",
            tags: ["classical", "orchestral", "symphony", "chamber", "opera", "piano", "soundtrack", "score", "film score", "neoclassical", "baroque"],
            preamp: -2.5,
            bands: [1.5, 1.0, 0.5, 0.0, -0.5, 0.0, 1.0, 1.5, 2.5, 2.5]
        ),
        EQProfile(
            id: "folk-acoustic",
            name: "Folk & Acoustic",
            category: "Acoustic & Jazz",
            description: "Acoustic guitar wooden warmth at 125–250 Hz with breathy vocal intimacy.",
            tags: ["folk", "acoustic", "singer-songwriter", "singer/songwriter", "unplugged", "indie folk", "chamber folk"],
            preamp: -3.0,
            bands: [-1.0, 0.5, 2.5, 1.5, -0.5, 1.5, 3.0, 2.5, 2.5, 1.0]
        ),
        EQProfile(
            id: "country-americana",
            name: "Country & Americana",
            category: "Acoustic & Jazz",
            description: "Balanced kick warmth, crisp steel and acoustic guitar twang, and clear lead vocals.",
            tags: ["country", "americana", "bluegrass", "alt-country", "country pop", "outlaw country", "roots", "honky tonk"],
            preamp: -3.0,
            bands: [2.0, 3.0, 1.5, 0.0, -1.0, 1.5, 3.0, 2.5, 1.5, 1.0]
        ),
        EQProfile(
            id: "funk-disco",
            name: "Funk & Disco",
            category: "Groove & Global",
            description: "Tight 64–125 Hz bassline pocket, slap-bass snap, and bright horn section punch.",
            tags: ["funk", "disco", "groove", "boogie", "p-funk", "city pop", "soul funk"],
            preamp: -4.0,
            bands: [2.5, 4.0, 3.0, 0.5, -1.5, 0.5, 2.5, 3.5, 2.5, 1.5]
        ),
        EQProfile(
            id: "reggae-dub",
            name: "Reggae & Dub",
            category: "Groove & Global",
            description: "Rich, round 64–125 Hz bassline weight with relaxed mids and smooth top end.",
            tags: ["reggae", "dub", "dancehall", "ska", "roots reggae", "lovers rock", "rocksteady"],
            preamp: -5.5,
            bands: [4.5, 5.5, 3.5, 1.0, -1.0, -0.5, 1.0, 1.5, 1.0, 0.5]
        ),
        EQProfile(
            id: "latin-afrobeats",
            name: "Latin & Afrobeats",
            category: "Groove & Global",
            description: "Percussive low-mid drive, rhythmic bounce, and vibrant vocal and brass clarity.",
            tags: ["latin", "reggaeton", "salsa", "bachata", "latin pop", "urbano", "afrobeats", "afropop", "amapiano", "samba", "cumbia", "corridos"],
            preamp: -4.5,
            bands: [4.0, 4.5, 2.5, 0.5, -1.0, 0.5, 2.0, 3.5, 3.0, 2.0]
        ),
        EQProfile(
            id: "vocal-podcast",
            name: "Vocal & Spoken Word",
            category: "Speech & Utility",
            description: "Cuts low rumble below 125 Hz and lifts 1–4 kHz speech intelligibility.",
            tags: ["podcast", "spoken word", "audiobook", "comedy", "talk", "a cappella", "choral", "speech", "interview"],
            preamp: -4.0,
            bands: [-5.0, -3.5, -1.5, 0.0, 1.5, 3.0, 4.0, 3.0, 1.0, -0.5]
        ),
        EQProfile(
            id: "late-night",
            name: "Late Night Loudness",
            category: "Speech & Utility",
            description: "Fletcher-Munson contour that keeps bass and sparkle full at quiet evening volumes.",
            tags: ["late night", "quiet", "low volume", "loudness", "evening"],
            preamp: -3.5,
            bands: [3.5, 3.0, 1.5, -0.5, -1.0, -0.5, 0.5, 1.5, 2.5, 3.5]
        ),
        EQProfile(
            id: "air-detail",
            name: "Air & Treble Sparkle",
            category: "Speech & Utility",
            description: "Adds openness, micro-detail, and upper-harmonic shimmer to warm speakers.",
            tags: ["bright", "air", "treble", "detail", "sparkle", "clarity"],
            preamp: -4.5,
            bands: [-0.5, 0.0, 0.0, 0.0, -0.5, 0.5, 2.0, 3.5, 4.5, 4.5]
        ),
        EQProfile(
            id: "clean-sub-boost",
            name: "Clean Sub-Bass Boost",
            category: "Speech & Utility",
            description: "Deep 32–64 Hz sub extension while trimming 250–500 Hz to avoid muddiness.",
            tags: ["bass boost", "sub-bass", "basshead", "deep bass"],
            preamp: -6.0,
            bands: [6.0, 4.5, 2.0, -1.0, -1.0, 0.0, 0.5, 1.0, 1.0, 0.5]
        )
    ]

    public static func profile(id: String) -> EQProfile? {
        profiles.first { $0.id == id }
    }

    public static func profile(named name: String) -> EQProfile? {
        profiles.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Detect whether a live (preamp, bands) reading from Music.app matches a curated profile.
    public static func matchingProfile(preamp: Double, bands: [Double], tolerance: Double = 0.2) -> EQProfile? {
        guard bands.count == 10 else { return nil }
        for p in profiles {
            if abs(p.preamp - preamp) <= tolerance &&
                zip(p.bands, bands).allSatisfy({ abs($0 - $1) <= tolerance }) {
                return p
            }
        }
        return nil
    }
}

/// Metadata-driven Smart Auto-EQ classifier.
public enum SmartEQEngine {
    private static let genericGenres: Set<String> = [
        "", "music", "other", "unknown", "audio", "songs", "general"
    ]

    private static let genreRules: [(keywords: [String], profileID: String, weight: Double)] = [
        (["hip-hop", "hip hop", "rap", "trap", "drill", "boom bap", "gangsta"], "hiphop-808", 10.0),
        (["r&b", "rnb", "neo-soul", "neo soul", "motown", "soul", "gospel", "quiet storm"], "rnb-neosoul", 9.5),
        (["drum & bass", "drum and bass", "dnb", "jungle", "dubstep", "uk garage", "breakbeat"], "dnb-bass", 10.0),
        (["electronic", "house", "techno", "trance", "edm", "electro", "dance", "synthwave", "club"], "electronic-house", 9.0),
        (["metal", "metalcore", "deathcore", "thrash", "hardcore", "punk", "emo", "screamo", "djent"], "modern-metal", 10.0),
        (["classic rock", "hard rock", "rock", "grunge", "psychedelic", "garage rock", "progressive rock", "arena rock"], "classic-rock", 8.5),
        (["indie", "alternative", "shoegaze", "dream pop", "post-punk", "britpop", "bedroom pop"], "indie-alt", 8.8),
        (["k-pop", "j-pop", "synthpop", "electropop", "dance pop", "pop"], "modern-pop", 8.0),
        (["ambient", "lo-fi", "lofi", "downtempo", "chillout", "chill", "trip-hop", "new age", "meditation", "sleep"], "ambient-lofi", 9.5),
        (["jazz", "blues", "bossa nova", "bebop", "swing", "big band"], "jazz-blues", 9.5),
        (["classical", "orchestra", "symphony", "chamber", "opera", "soundtrack", "score", "baroque", "neoclassical"], "classical-score", 9.5),
        (["folk", "acoustic", "singer-songwriter", "singer/songwriter", "unplugged"], "folk-acoustic", 9.0),
        (["country", "americana", "bluegrass", "honky tonk"], "country-americana", 9.5),
        (["funk", "disco", "nu-disco", "city pop", "boogie"], "funk-disco", 9.5),
        (["reggae", "dub", "dancehall", "ska", "rocksteady"], "reggae-dub", 10.0),
        (["latin", "reggaeton", "salsa", "bachata", "urbano", "afrobeats", "afropop", "amapiano", "cumbia", "samba", "corridos", "musica mexicana"], "latin-afrobeats", 9.5),
        (["podcast", "spoken word", "audiobook", "comedy", "speech", "a cappella"], "vocal-podcast", 10.0),
    ]

    private static let titleCues: [(keywords: [String], profileID: String, weight: Double, label: String)] = [
        (["acoustic", "unplugged", "stripped"], "folk-acoustic", 6.5, "acoustic mix cue"),
        (["lo-fi", "lofi", "chillhop", "beats to study"], "ambient-lofi", 6.5, "lo-fi cue"),
        (["symphony", "concerto", "sonata", "nocturne", "op.", "philharmonic", "quartet"], "classical-score", 6.0, "classical cue"),
        (["club mix", "extended mix", "techno remix", "house remix", "edm remix"], "electronic-house", 5.5, "club remix cue"),
        (["dub mix", "dub version"], "reggae-dub", 5.5, "dub cue"),
        (["podcast", "episode", "ep.", "audiobook"], "vocal-podcast", 7.0, "spoken-word cue"),
    ]

    private static let artistHints: [(artists: [String], profileID: String)] = [
        (["daft punk", "justice", "deadmau5", "disclosure", "fred again", "calvin harris", "skrillex", "kaytranada", "aphex twin", "four tet", "bicep", "tiesto", "avicii"], "electronic-house"),
        (["kendrick lamar", "drake", "kanye west", "ye", "travis scott", "playboi carti", "j. cole", "future", "tyler, the creator", "mf doom", "nas", "outkast", "a$ap rocky", "21 savage", "metro boomin"], "hiphop-808"),
        (["frank ocean", "sza", "the weeknd", "daniel caesar", "d'angelo", "erykah badu", "anderson .paak", "h.e.r.", "steve lacy", "summer walker", "brent faiyaz", "marvin gaye"], "rnb-neosoul"),
        (["eagles", "led zeppelin", "pink floyd", "queen", "fleetwood mac", "ac/dc", "nirvana", "foo fighters", "red hot chili peppers", "the rolling stones", "the beatles", "jimi hendrix"], "classic-rock"),
        (["metallica", "slipknot", "deftones", "system of a down", "tool", "bring me the horizon", "linkin park", "rage against the machine", "iron maiden", "black sabbath", "megadeth"], "modern-metal"),
        (["radiohead", "tame impala", "arctic monkeys", "the strokes", "vampire weekend", "phoebe bridgers", "mac demarco", "mitski", "bon iver", "beach house", "men i trust", "clairo"], "indie-alt"),
        (["taylor swift", "dua lipa", "billie eilish", "ariana grande", "olivia rodrigo", "sabrina carpenter", "charli xcx", "bruno mars", "harry styles", "katy perry", "newjeans"], "modern-pop"),
        (["miles davis", "john coltrane", "bill evans", "chet baker", "herbie hancock", "kamasi washington", "robert glasper", "nina simone", "ella fitzgerald"], "jazz-blues"),
        (["ludovico einaudi", "max richter", "hans zimmer", "joe hisaishi", "yo-yo ma", "olafur arnalds", "debussy", "chopin", "mozart", "beethoven", "bach"], "classical-score"),
        (["morgan wallen", "zach bryan", "chris stapleton", "luke combs", "kacey musgraves", "tyler childers", "johnny cash", "dolly parton", "shaboozey"], "country-americana"),
        (["bad bunny", "karol g", "feid", "burna boy", "wizkid", "tems", "rema", "peso pluma", "rosalia", "j balvin"], "latin-afrobeats"),
        (["bob marley", "peter tosh", "chronixx", "protoje", "damian marley", "sublime"], "reggae-dub"),
        (["nujabes", "j dilla", "boards of canada", "brian eno", "tycho", "khruangbin"], "ambient-lofi"),
        (["earth, wind & fire", "earth, wind and fire", "chic", "stevie wonder", "prince", "jamiroquai", "vulfpeck", "parcels"], "funk-disco"),
    ]

    public static func needsGenreEnrichment(_ input: TrackEQInput) -> Bool {
        let g = input.genre.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return genericGenres.contains(g)
    }

    public static func match(_ input: TrackEQInput, fallbackID: String = "harman-warmth") -> EQMatchResult {
        var scores: [String: Double] = [:]
        var reasons: [String: [String]] = [:]

        let normGenre = input.genre.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normTitle = input.title.lowercased()
        let normAlbum = input.album.lowercased()
        let normArtist = input.artist.lowercased()
        let titleAlbum = "\(normTitle) \(normAlbum)"

        if !genericGenres.contains(normGenre) {
            for rule in genreRules {
                for kw in rule.keywords {
                    if normGenre == kw {
                        scores[rule.profileID, default: 0] += rule.weight * 1.4
                        reasons[rule.profileID, default: []].append("genre '\(input.genre)'")
                        break
                    } else if normGenre.contains(kw) {
                        scores[rule.profileID, default: 0] += rule.weight
                        reasons[rule.profileID, default: []].append("genre '\(input.genre)'")
                        break
                    }
                }
            }
        }

        for cue in titleCues {
            if cue.keywords.contains(where: { titleAlbum.contains($0) }) {
                scores[cue.profileID, default: 0] += cue.weight
                reasons[cue.profileID, default: []].append(cue.label)
            }
        }

        let artistWeight = genericGenres.contains(normGenre) ? 7.5 : 2.5
        for hint in artistHints {
            if hint.artists.contains(where: { normArtist.contains($0) }) {
                scores[hint.profileID, default: 0] += artistWeight
                reasons[hint.profileID, default: []].append("artist '\(input.artist)'")
            }
        }

        if input.year > 0 && input.year < 1960 && scores["classical-score"] == nil && scores["jazz-blues"] != nil {
            scores["jazz-blues", default: 0] += 0.5
        }

        if let best = scores.max(by: { $0.value < $1.value }),
           let profile = EQCatalog.profile(id: best.key) {
            let conf = min(0.99, max(0.45, best.value / 14.0))
            let uniqueReasons = Array(NSOrderedSet(array: reasons[best.key] ?? [])) as? [String] ?? []
            let reasonText = uniqueReasons.isEmpty
                ? "Matched \(profile.name)"
                : "Matched " + uniqueReasons.prefix(2).joined(separator: " + ")
            return EQMatchResult(profile: profile, confidence: conf, reason: reasonText)
        }

        let fallback = EQCatalog.profile(id: fallbackID) ?? EQCatalog.profiles[1]
        return EQMatchResult(
            profile: fallback,
            confidence: 0.35,
            reason: "Default balanced profile (no genre metadata)"
        )
    }
}
