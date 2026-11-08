import Testing
@testable import SonorisCore

@Suite("Smart Auto-EQ & Catalog")
struct SmartEQTests {
    @Test("22 curated EQ profiles enforce headroom, smoothness, and distinctness")
    func catalogCompletenessAndInvariants() {
        #expect(EQCatalog.profiles.count == 22)
        let ids = Set(EQCatalog.profiles.map(\.id))
        #expect(ids.count == 22)
        for p in EQCatalog.profiles {
            #expect(p.bands.count == 10)
            #expect(!p.description.isEmpty)
            #expect(!p.tags.isEmpty)
            for b in p.bands {
                #expect(b >= -12.0 && b <= 12.0)
            }
            #expect(p.preamp >= -12.0 && p.preamp <= 12.0)
            // Zero-clipping headroom
            let maxBoost = max(0.0, p.bands.max() ?? 0.0)
            #expect(p.preamp <= -maxBoost, "\(p.id) preamp \(p.preamp) exceeds headroom -\(maxBoost)")
            // Smoothness across adjacent octaves
            for i in 0..<(p.bands.count - 1) {
                #expect(abs(p.bands[i + 1] - p.bands[i]) <= 3.0, "\(p.id) abrupt jump at band \(i)")
            }
            // Live curve matching
            let matched = EQCatalog.matchingProfile(preamp: p.preamp, bands: p.bands)
            #expect(matched?.id == p.id)
        }
        // Pairwise distinctness
        for i in 0..<EQCatalog.profiles.count {
            for j in (i + 1)..<EQCatalog.profiles.count {
                let a = EQCatalog.profiles[i], b = EQCatalog.profiles[j]
                let l1 = zip(a.bands, b.bands).reduce(0.0) { $0 + abs($1.0 - $1.1) }
                #expect(l1 >= 3.5, "\(a.id) and \(b.id) too similar (L1=\(l1))")
            }
        }
        #expect(EQCatalog.matchingProfile(preamp: 0, bands: [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]) == nil)
    }

    @Test("Classifies broad genre metadata accurately")
    func broadGenreClassification() {
        let cases: [(TrackEQInput, String)] = [
            (TrackEQInput(title: "One More Time", artist: "Daft Punk", album: "Discovery", genre: "Dance"), "electronic-house"),
            (TrackEQInput(title: "HUMBLE.", artist: "Kendrick Lamar", album: "DAMN.", genre: "Hip-Hop/Rap"), "hiphop-808"),
            (TrackEQInput(title: "Hotel California", artist: "Eagles", album: "Hotel California", genre: "Rock"), "classic-rock"),
            (TrackEQInput(title: "Master of Puppets", artist: "Metallica", album: "Master of Puppets", genre: "Metal"), "modern-metal"),
            (TrackEQInput(title: "Kill Bill", artist: "SZA", album: "SOS", genre: "R&B/Soul"), "rnb-neosoul"),
            (TrackEQInput(title: "So What", artist: "Miles Davis", album: "Kind of Blue", genre: "Jazz"), "jazz-blues"),
            (TrackEQInput(title: "Clair de Lune", artist: "Claude Debussy", album: "Suite Bergamasque", genre: "Classical"), "classical-score"),
            (TrackEQInput(title: "Y.M.C.A.", artist: "Village People", album: "Cruisin'", genre: "Disco"), "funk-disco"),
            (TrackEQInput(title: "Sandman", artist: "Morgan Wallen", album: "Dangerous", genre: "Country"), "country-americana"),
            (TrackEQInput(title: "Three Little Birds", artist: "Bob Marley", album: "Exodus", genre: "Reggae"), "reggae-dub"),
            (TrackEQInput(title: "Tití Me Preguntó", artist: "Bad Bunny", album: "Un Verano Sin Ti", genre: "Urbano latino"), "latin-afrobeats"),
            (TrackEQInput(title: "Bangarang", artist: "Skrillex", album: "Bangarang", genre: "Dubstep"), "dnb-bass"),
            (TrackEQInput(title: "The Less I Know The Better", artist: "Tame Impala", album: "Currents", genre: "Alternative"), "indie-alt"),
            (TrackEQInput(title: "Espresso", artist: "Sabrina Carpenter", album: "Short n' Sweet", genre: "Pop"), "modern-pop"),
            (TrackEQInput(title: "Skinny Love", artist: "Bon Iver", album: "For Emma", genre: "Singer/Songwriter"), "folk-acoustic"),
            (TrackEQInput(title: "Music for Airports", artist: "Brian Eno", album: "Ambient 1", genre: "Ambient"), "ambient-lofi"),
            (TrackEQInput(title: "Huberman Lab Ep. 42", artist: "Andrew Huberman", album: "Huberman Lab", genre: "Podcast"), "vocal-podcast"),
        ]

        for (input, expectedID) in cases {
            let result = SmartEQEngine.match(input)
            #expect(result.profile.id == expectedID, "\(input.title) (\(input.genre)) got \(result.profile.id)")
            #expect(result.confidence >= 0.5)
        }
    }

    @Test("Handles title cues, artist priors, and missing metadata fallback")
    func titleCuesAndArtistFallbacksWithoutGenre() {
        let acousticOverride = SmartEQEngine.match(
            TrackEQInput(title: "Take On Me (Acoustic)", artist: "a-ha", album: "MTV Unplugged", genre: "")
        )
        #expect(acousticOverride.profile.id == "folk-acoustic")

        let artistFallback = SmartEQEngine.match(
            TrackEQInput(title: "Nights", artist: "Frank Ocean", album: "Blonde", genre: "Music")
        )
        #expect(artistFallback.profile.id == "rnb-neosoul")
        #expect(SmartEQEngine.needsGenreEnrichment(
            TrackEQInput(title: "Nights", artist: "Frank Ocean", album: "Blonde", genre: "Music")
        ))

        let unknownFallback = SmartEQEngine.match(
            TrackEQInput(title: "Untitled Demo 4", artist: "Unknown Artist", album: "Sketches", genre: "")
        )
        #expect(unknownFallback.profile.id == "harman-warmth")
    }
}
