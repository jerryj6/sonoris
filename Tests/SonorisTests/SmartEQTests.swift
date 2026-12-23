import XCTest
@testable import SonorisCore

final class SmartEQTests: XCTestCase {
    func testCatalogCompletenessAndInvariants() {
        XCTAssertEqual(EQCatalog.profiles.count, 42)
        XCTAssertEqual(Set(EQCatalog.profiles.map(\.id)).count, 42)
        for p in EQCatalog.profiles {
            XCTAssertEqual(p.bands.count, 10)
            XCTAssertFalse(p.description.isEmpty)
            XCTAssertFalse(p.tags.isEmpty)
            for b in p.bands {
                XCTAssertTrue(b >= -12.0 && b <= 12.0, "\(p.id) band out of range: \(b)")
            }
            XCTAssertTrue(p.preamp >= -12.0 && p.preamp <= 12.0)
            let maxBoost = max(0.0, p.bands.max() ?? 0.0)
            XCTAssertLessThanOrEqual(p.preamp, -maxBoost, "\(p.id) preamp \(p.preamp) exceeds headroom -\(maxBoost)")
            for i in 0..<(p.bands.count - 1) {
                XCTAssertLessThanOrEqual(abs(p.bands[i + 1] - p.bands[i]), 3.0, "\(p.id) abrupt jump at band \(i)")
            }
            XCTAssertEqual(EQCatalog.matchingProfile(preamp: p.preamp, bands: p.bands)?.id, p.id)
            XCTAssertEqual(EQCatalog.profile(id: p.id)?.id, p.id)
            for tgt in [EQOutputTarget.airpods, .speaker, .iphone] {
                let comp = EQCatalog.composed(profile: p, target: tgt)
                XCTAssertEqual(comp.bands.count, 10)
                XCTAssertTrue(comp.bands.allSatisfy { $0 >= -12.0 && $0 <= 12.0 })
                XCTAssertTrue(comp.preamp >= -12.0 && comp.preamp <= 0.0)
            }
        }
        for i in 0..<EQCatalog.profiles.count {
            for j in (i + 1)..<EQCatalog.profiles.count {
                let a = EQCatalog.profiles[i], b = EQCatalog.profiles[j]
                let l1 = zip(a.bands, b.bands).reduce(0.0) { $0 + abs($1.0 - $1.1) }
                XCTAssertGreaterThanOrEqual(l1, 2.0, "\(a.id) and \(b.id) too similar (L1=\(l1))")
            }
        }
        XCTAssertNil(EQCatalog.matchingProfile(preamp: 0, bands: [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]))
        XCTAssertNil(EQCatalog.profile(id: "does-not-exist"))
    }

    func testBroadGenreClassification() {
        let cases: [(TrackEQInput, String)] = [
            (TrackEQInput(title: "One More Time", artist: "Daft Punk", album: "Discovery", genre: "Dance"), "electronic-house"),
            (TrackEQInput(title: "HUMBLE.", artist: "Kendrick Lamar", album: "DAMN.", genre: "Hip-Hop/Rap"), "hiphop-808"),
            (TrackEQInput(title: "FE!N", artist: "Travis Scott", album: "UTOPIA", genre: "Trap"), "trap-sub"),
            (TrackEQInput(title: "Hotel California", artist: "Eagles", album: "Hotel California", genre: "Rock"), "classic-rock"),
            (TrackEQInput(title: "Master of Puppets", artist: "Metallica", album: "Master of Puppets", genre: "Metal"), "modern-metal"),
            (TrackEQInput(title: "Kill Bill", artist: "SZA", album: "SOS", genre: "R&B/Soul"), "rnb-neosoul"),
            (TrackEQInput(title: "So What", artist: "Miles Davis", album: "Kind of Blue", genre: "Jazz"), "jazz-blues"),
            (TrackEQInput(title: "Symphony No. 5", artist: "Beethoven", album: "Symphonies", genre: "Classical"), "classical-score"),
            (TrackEQInput(title: "Clair de Lune", artist: "Claude Debussy", album: "Solo Piano", genre: "Piano"), "solo-piano"),
            (TrackEQInput(title: "Time", artist: "Hans Zimmer", album: "Inception (Original Motion Picture Soundtrack)", genre: "Soundtrack"), "cinema-score"),
            (TrackEQInput(title: "Y.M.C.A.", artist: "Village People", album: "Cruisin'", genre: "Disco"), "funk-disco"),
            (TrackEQInput(title: "Sandman", artist: "Morgan Wallen", album: "Dangerous", genre: "Country"), "country-americana"),
            (TrackEQInput(title: "Three Little Birds", artist: "Bob Marley", album: "Exodus", genre: "Reggae"), "reggae-dub"),
            (TrackEQInput(title: "Tití Me Preguntó", artist: "Bad Bunny", album: "Un Verano Sin Ti", genre: "Urbano latino"), "latin-afrobeats"),
            (TrackEQInput(title: "Last Last", artist: "Burna Boy", album: "Love, Damini", genre: "Afrobeats"), "afrobeats-amapiano"),
            (TrackEQInput(title: "Bangarang", artist: "Skrillex", album: "Bangarang", genre: "Dubstep"), "dnb-bass"),
            (TrackEQInput(title: "The Less I Know The Better", artist: "Tame Impala", album: "Currents", genre: "Alternative"), "indie-alt"),
            (TrackEQInput(title: "Espresso", artist: "Sabrina Carpenter", album: "Short n' Sweet", genre: "Pop"), "modern-pop"),
            (TrackEQInput(title: "Super Shy", artist: "NewJeans", album: "Get Up", genre: "K-Pop"), "kpop-jpop"),
            (TrackEQInput(title: "Skinny Love", artist: "Bon Iver", album: "For Emma", genre: "Singer/Songwriter"), "folk-acoustic"),
            (TrackEQInput(title: "Music for Airports", artist: "Brian Eno", album: "Ambient 1", genre: "Ambient"), "ambient-lofi"),
            (TrackEQInput(title: "Huberman Lab Ep. 42", artist: "Andrew Huberman", album: "Huberman Lab", genre: "Podcast"), "vocal-podcast"),
        ]
        for (input, expectedID) in cases {
            let result = SmartEQEngine.match(input)
            XCTAssertEqual(result.profile.id, expectedID, "\(input.title) (\(input.genre)) got \(result.profile.id)")
            XCTAssertGreaterThanOrEqual(result.confidence, 0.5)
        }
    }

    func testTitleCuesArtistFallbacksAndEdgeCases() {
        let acousticOverride = SmartEQEngine.match(
            TrackEQInput(title: "Take On Me (Acoustic)", artist: "a-ha", album: "MTV Unplugged", genre: "")
        )
        XCTAssertEqual(acousticOverride.profile.id, "folk-acoustic")

        let artistFallback = SmartEQEngine.match(
            TrackEQInput(title: "Nights", artist: "Frank Ocean", album: "Blonde", genre: "Music")
        )
        XCTAssertEqual(artistFallback.profile.id, "quiet-storm")
        XCTAssertTrue(SmartEQEngine.needsGenreEnrichment(
            TrackEQInput(title: "Nights", artist: "Frank Ocean", album: "Blonde", genre: "Music")
        ))

        let unknownFallback = SmartEQEngine.match(
            TrackEQInput(title: "Untitled Demo 4", artist: "Unknown Artist", album: "Sketches", genre: "")
        )
        XCTAssertEqual(unknownFallback.profile.id, "harman-warmth")

        let emptyFallback = SmartEQEngine.match(
            TrackEQInput(title: "", artist: "", album: "", genre: "")
        )
        XCTAssertEqual(emptyFallback.profile.id, "harman-warmth")
    }
}
