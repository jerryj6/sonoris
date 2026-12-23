#!/bin/sh
set -eu
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
TMP="$(mktemp "${TMPDIR:-/tmp}/sonoris-eq-XXXXXX.swift")"
trap 'rm -f "$TMP"' EXIT

sed 's/public //g' "$ROOT/Sources/SonorisCore/EQProfiles.swift" > "$TMP"
cat >> "$TMP" <<'SWIFT'

func check(_ cond: Bool, _ msg: String) {
    if !cond { fputs("FAIL: \(msg)\n", stderr); exit(1) }
}

check(EQCatalog.profiles.count == 42, "expected 42 profiles, got \(EQCatalog.profiles.count)")
check(Set(EQCatalog.profiles.map(\.id)).count == 42, "duplicate profile IDs")
for p in EQCatalog.profiles {
    check(p.bands.count == 10, "\(p.id) band count")
    check(!p.description.isEmpty && !p.tags.isEmpty, "\(p.id) metadata")
    check(p.bands.allSatisfy { $0 >= -12 && $0 <= 12 }, "\(p.id) band range")
    check(p.preamp >= -12 && p.preamp <= 12, "\(p.id) preamp range")
    let maxBoost = max(0.0, p.bands.max() ?? 0.0)
    check(p.preamp <= -maxBoost, "\(p.id) preamp headroom")
    for i in 0..<(p.bands.count - 1) {
        check(abs(p.bands[i + 1] - p.bands[i]) <= 3.0, "\(p.id) jump at band \(i)")
    }
    check(EQCatalog.matchingProfile(preamp: p.preamp, bands: p.bands)?.id == p.id, "\(p.id) self-match")
    check(EQCatalog.profile(id: p.id)?.id == p.id, "\(p.id) lookup")
    for tgt in [EQOutputTarget.airpods, .speaker, .iphone] {
        let comp = EQCatalog.composed(profile: p, target: tgt)
        check(comp.bands.count == 10 && comp.bands.allSatisfy { $0 >= -12 && $0 <= 12 }, "\(p.id)[\(tgt.rawValue)] range")
        check(comp.preamp >= -12 && comp.preamp <= 0, "\(p.id)[\(tgt.rawValue)] preamp")
    }
}
for i in 0..<EQCatalog.profiles.count {
    for j in (i + 1)..<EQCatalog.profiles.count {
        let a = EQCatalog.profiles[i], b = EQCatalog.profiles[j]
        let l1 = zip(a.bands, b.bands).reduce(0.0) { $0 + abs($1.0 - $1.1) }
        check(l1 >= 2.0, "\(a.id) vs \(b.id) L1=\(l1)")
    }
}
check(EQCatalog.matchingProfile(preamp: 0, bands: [1,2,3,4,5,6,7,8,9,10]) == nil, "non-matching curve")
check(EQCatalog.profile(id: "does-not-exist") == nil, "missing profile")

let cases: [(TrackEQInput, String)] = [
    (.init(title: "One More Time", artist: "Daft Punk", album: "Discovery", genre: "Dance"), "electronic-house"),
    (.init(title: "HUMBLE.", artist: "Kendrick Lamar", album: "DAMN.", genre: "Hip-Hop/Rap"), "hiphop-808"),
    (.init(title: "FE!N", artist: "Travis Scott", album: "UTOPIA", genre: "Trap"), "trap-sub"),
    (.init(title: "Hotel California", artist: "Eagles", album: "Hotel California", genre: "Rock"), "classic-rock"),
    (.init(title: "Master of Puppets", artist: "Metallica", album: "Master of Puppets", genre: "Metal"), "modern-metal"),
    (.init(title: "Kill Bill", artist: "SZA", album: "SOS", genre: "R&B/Soul"), "rnb-neosoul"),
    (.init(title: "So What", artist: "Miles Davis", album: "Kind of Blue", genre: "Jazz"), "jazz-blues"),
    (.init(title: "Symphony No. 5", artist: "Beethoven", album: "Symphonies", genre: "Classical"), "classical-score"),
    (.init(title: "Clair de Lune", artist: "Claude Debussy", album: "Solo Piano", genre: "Piano"), "solo-piano"),
    (.init(title: "Time", artist: "Hans Zimmer", album: "Inception (Original Motion Picture Soundtrack)", genre: "Soundtrack"), "cinema-score"),
    (.init(title: "Y.M.C.A.", artist: "Village People", album: "Cruisin'", genre: "Disco"), "funk-disco"),
    (.init(title: "Sandman", artist: "Morgan Wallen", album: "Dangerous", genre: "Country"), "country-americana"),
    (.init(title: "Three Little Birds", artist: "Bob Marley", album: "Exodus", genre: "Reggae"), "reggae-dub"),
    (.init(title: "Tití Me Preguntó", artist: "Bad Bunny", album: "Un Verano Sin Ti", genre: "Urbano latino"), "latin-afrobeats"),
    (.init(title: "Last Last", artist: "Burna Boy", album: "Love, Damini", genre: "Afrobeats"), "afrobeats-amapiano"),
    (.init(title: "Bangarang", artist: "Skrillex", album: "Bangarang", genre: "Dubstep"), "dnb-bass"),
    (.init(title: "The Less I Know The Better", artist: "Tame Impala", album: "Currents", genre: "Alternative"), "indie-alt"),
    (.init(title: "Espresso", artist: "Sabrina Carpenter", album: "Short n' Sweet", genre: "Pop"), "modern-pop"),
    (.init(title: "Super Shy", artist: "NewJeans", album: "Get Up", genre: "K-Pop"), "kpop-jpop"),
    (.init(title: "Skinny Love", artist: "Bon Iver", album: "For Emma", genre: "Singer/Songwriter"), "folk-acoustic"),
    (.init(title: "Music for Airports", artist: "Brian Eno", album: "Ambient 1", genre: "Ambient"), "ambient-lofi"),
    (.init(title: "Huberman Lab Ep. 42", artist: "Andrew Huberman", album: "Huberman Lab", genre: "Podcast"), "vocal-podcast"),
]
for (input, expected) in cases {
    let r = SmartEQEngine.match(input)
    check(r.profile.id == expected, "\(input.title) got \(r.profile.id) expected \(expected)")
    check(r.confidence >= 0.5, "\(input.title) low confidence")
}
check(SmartEQEngine.match(.init(title: "Take On Me (Acoustic)", artist: "a-ha", album: "MTV Unplugged", genre: "")).profile.id == "folk-acoustic", "acoustic override")
check(SmartEQEngine.match(.init(title: "Nights", artist: "Frank Ocean", album: "Blonde", genre: "Music")).profile.id == "quiet-storm", "artist fallback")
check(SmartEQEngine.needsGenreEnrichment(.init(title: "Nights", artist: "Frank Ocean", album: "Blonde", genre: "Music")), "genre enrichment check")
check(SmartEQEngine.match(.init(title: "Untitled Demo 4", artist: "Unknown Artist", album: "Sketches", genre: "")).profile.id == "harman-warmth", "unknown fallback")
check(SmartEQEngine.match(.init(title: "", artist: "", album: "", genre: "")).profile.id == "harman-warmth", "empty fallback")
print("EQ checks passed (42 profiles x 4 output targets, 22 genres, 5 overrides/edges)")
SWIFT

swift "$TMP"
python3 "$ROOT/tools/simulate_eq.py"
