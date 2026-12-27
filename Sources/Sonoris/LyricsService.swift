import Foundation

/// Multi-tier live synced lyrics resolver with memory + disk caching.
/// Tier 1: Apple Music syllable/word-by-word synced JSON (via iTunes Adam ID -> PaxSenix public TTML/JSON API)
/// Tier 2: Line-synced LRC (via lrclib.net public API)
/// Tier 3: Local embedded lyrics from Music.app (`lyrics of current track`)
actor LyricsService {
    static let shared = LyricsService()

    struct LyricWord: Codable, Sendable {
        var t: String      // text
        var s: Int         // start ms
        var e: Int         // end ms
        var p: Bool = false // intra-word syllable part (no trailing space)
    }

    struct LyricLine: Codable, Sendable {
        var s: Int                    // start ms
        var e: Int                    // end ms
        var text: String              // full plain line
        var words: [LyricWord]?       // syllable/word timings if available
        var bg: [LyricWord]?          // background vocal words if available
        var bgText: String?           // plain background vocal text
        var right: Bool = false       // opposite-turn / duet right alignment (agent v2)
    }

    struct LyricsPayload: Codable, Sendable {
        var trackId: String
        var sync: String              // "syllable" | "line" | "plain" | "none"
        var source: String
        var lines: [LyricLine]
    }

    private var memCache: [String: LyricsPayload] = [:]
    private var adamCache: [String: String] = [:]
    private var inFlight: [String: Task<LyricsPayload, Never>] = [:]
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 5
        cfg.timeoutIntervalForResource = 7
        return URLSession(configuration: cfg)
    }()

    private let cacheDir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Sonoris/lyrics", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private static func isPoisonedZeroTimestampCache(_ p: LyricsPayload) -> Bool {
        guard p.sync == "line" || p.sync == "syllable", !p.lines.isEmpty else { return false }
        return p.lines.allSatisfy { $0.s <= 0 }
    }

    func lyrics(trackID: String, storeID: String? = nil, title: String, artist: String, album: String, duration: Double, demoMode: Bool) async -> LyricsPayload {
        if demoMode { return Self.demoLyrics(trackID: trackID, title: title) }
        let key = "\(artist.lowercased().trimmingCharacters(in: .whitespaces))|\(title.lowercased().trimmingCharacters(in: .whitespaces))"
        if let hit = memCache[key], !Self.isPoisonedZeroTimestampCache(hit) {
            var copy = hit; copy.trackId = trackID; return copy
        }
        let diskURL = cacheDir.appendingPathComponent("\(Self.hashHex(key)).json")
        if let d = try? Data(contentsOf: diskURL), var hit = try? JSONDecoder().decode(LyricsPayload.self, from: d) {
            if Self.isPoisonedZeroTimestampCache(hit) {
                try? FileManager.default.removeItem(at: diskURL)
            } else {
                hit.trackId = trackID
                memCache[key] = hit
                return hit
            }
        }
        if let existing = inFlight[key] {
            var res = await existing.value
            res.trackId = trackID
            return res
        }
        let task = Task<LyricsPayload, Never> {
            await self.resolve(trackID: trackID, storeID: storeID, title: title, artist: artist, album: album, duration: duration)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight.removeValue(forKey: key)
        if result.sync != "none" {
            memCache[key] = result
            if let data = try? JSONEncoder().encode(result) { try? data.write(to: diskURL, options: .atomic) }
        }
        return result
    }

    func jsonString(for payload: LyricsPayload) -> String {
        guard let d = try? JSONEncoder().encode(payload), let s = String(data: d, encoding: .utf8) else {
            return "{\"trackId\":\"\(payload.trackId)\",\"sync\":\"none\",\"source\":\"none\",\"lines\":[]}"
        }
        return s
    }

    private func resolve(trackID: String, storeID: String?, title: String, artist: String, album: String, duration: Double) async -> LyricsPayload {
        let cleanTitle = Self.cleanTitle(title)
        let cleanArtist = Self.cleanArtist(artist)
        // Race Tier 1 (Apple Music syllable/line using direct Adam ID when known) and Tier 2 (LRCLIB line-synced) in parallel
        async let tier1: LyricsPayload? = {
            let directID = (storeID?.isEmpty == false) ? storeID : nil
            if let directID, let am = await self.fetchAppleMusicLyrics(adamID: directID, trackID: trackID), !am.lines.isEmpty {
                return am
            }
            guard let adamID = await self.resolveAdamID(title: cleanTitle, artist: cleanArtist, album: album, duration: duration) else { return nil }
            if adamID == directID { return nil }
            return await self.fetchAppleMusicLyrics(adamID: adamID, trackID: trackID)
        }()
        async let tier2: LyricsPayload? = self.fetchLRCLib(trackID: trackID, title: cleanTitle, artist: cleanArtist, album: album, duration: duration)

        let amRes = await tier1
        let lrcRes = await tier2
        // Prefer synced lyrics over unsynced plain lyrics across tiers!
        if let am = amRes, !am.lines.isEmpty, am.sync == "syllable" || am.sync == "line" { return am }
        if let lrc = lrcRes, !lrc.lines.isEmpty, lrc.sync == "line" { return lrc }
        if let am = amRes, !am.lines.isEmpty { return am }
        if let lrc = lrcRes, !lrc.lines.isEmpty { return lrc }
        // Tier 3: Local embedded lyrics in Music.app
        if let local = await Task.detached(operation: { MusicController.shared.currentTrackLyrics() }).value, !local.isEmpty {
            let lines = local.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .map { LyricLine(s: 0, e: 0, text: $0, words: nil, bg: nil, bgText: nil, right: false) }
            if !lines.isEmpty { return LyricsPayload(trackId: trackID, sync: "plain", source: "music", lines: lines) }
        }
        return LyricsPayload(trackId: trackID, sync: "none", source: "none", lines: [])
    }

    private func resolveAdamID(title: String, artist: String, album: String, duration: Double) async -> String? {
        let ck = "\(artist.lowercased())|\(title.lowercased())|\(Int(duration.rounded()))"
        if let hit = adamCache[ck] { return hit }
        guard var c = URLComponents(string: "https://itunes.apple.com/search") else { return nil }
        c.queryItems = [
            .init(name: "term", value: "\(artist) \(title)"),
            .init(name: "entity", value: "song"),
            .init(name: "media", value: "music"),
            .init(name: "limit", value: "10")
        ]
        guard let url = c.url, let (data, _) = try? await session.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = obj["results"] as? [[String: Any]], !results.isEmpty else { return nil }
        let targetArtist = Self.normCompare(artist), targetTitle = Self.normCompare(title), targetAlbum = Self.normCompare(album)
        var bestID: String?
        var bestScore = -1000
        for r in results {
            guard let tid = (r["trackId"] as? NSNumber)?.stringValue, !tid.isEmpty else { continue }
            let rArtist = Self.normCompare(r["artistName"] as? String ?? "")
            let rTitle = Self.normCompare(Self.cleanTitle(r["trackName"] as? String ?? ""))
            let rAlbum = Self.normCompare(r["collectionName"] as? String ?? "")
            let rDur = ((r["trackTimeMillis"] as? NSNumber)?.doubleValue ?? 0) / 1000.0
            var score = 0
            if !targetArtist.isEmpty {
                if rArtist == targetArtist { score += 60 }
                else if rArtist.contains(targetArtist) || targetArtist.contains(rArtist) { score += 35 }
                else { score -= 50 }
            }
            if !targetTitle.isEmpty {
                if rTitle == targetTitle { score += 45 }
                else if rTitle.contains(targetTitle) || targetTitle.contains(rTitle) { score += 20 }
                else { score -= 30 }
            }
            if !targetAlbum.isEmpty && !rAlbum.isEmpty {
                if rAlbum == targetAlbum || rAlbum.contains(targetAlbum) || targetAlbum.contains(rAlbum) { score += 20 }
            }
            if duration > 10 && rDur > 10 {
                let diff = abs(rDur - duration)
                if diff <= 1.8 { score += 40 }
                else if diff <= 4.0 { score += 16 }
                else if diff > 15.0 { score -= 85 }
                else if diff > 5.5 { score -= 35 }
            }
            if score > bestScore { bestScore = score; bestID = tid }
        }
        guard bestScore >= 40, let id = bestID else { return nil }
        if adamCache.count > 256 { adamCache.removeAll() }
        adamCache[ck] = id
        return id
    }

    private static func normCompare(_ s: String) -> String {
        s.lowercased()
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: #"[^a-z0-9 ]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    private func fetchAppleMusicLyrics(adamID: String, trackID: String) async -> LyricsPayload? {
        guard let url = URL(string: "https://lyrics.paxsenix.org/apple-music/lyrics?id=\(adamID)") else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Sonoris/1.4", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = obj["content"] as? [[String: Any]], !content.isEmpty else { return nil }

        let kind = (obj["type"] as? String ?? "").lowercased()
        let isSyllable = kind.contains("syllable") || kind.contains("word")
        var lines: [LyricLine] = []
        lines.reserveCapacity(content.count)

        for item in content {
            let s = (item["timestamp"] as? NSNumber)?.intValue ?? 0
            let e = (item["endtime"] as? NSNumber)?.intValue ?? (s + ((item["duration"] as? NSNumber)?.intValue ?? 3000))
            let opp = (item["oppositeTurn"] as? Bool) ?? ((item["agent"] as? String) == "v2")
            var words: [LyricWord] = []
            var built = ""
            if let arr = item["text"] as? [[String: Any]] {
                for w in arr {
                    let txt = w["text"] as? String ?? ""
                    if txt.isEmpty { continue }
                    let ws = (w["timestamp"] as? NSNumber)?.intValue ?? s
                    let we = (w["endtime"] as? NSNumber)?.intValue ?? (ws + ((w["duration"] as? NSNumber)?.intValue ?? 250))
                    let part = (w["part"] as? Bool) ?? false
                    words.append(LyricWord(t: txt, s: ws, e: max(ws + 40, we), p: part))
                    built += txt + (part ? "" : " ")
                }
            } else if let str = item["text"] as? String {
                built = str
            }
            let trimmed = built.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            var bgWords: [LyricWord]? = nil
            var bgBuilt = ""
            if let bgArr = item["backgroundText"] as? [[String: Any]], !bgArr.isEmpty {
                var bw: [LyricWord] = []
                for w in bgArr {
                    let txt = w["text"] as? String ?? ""
                    if txt.isEmpty { continue }
                    let ws = (w["timestamp"] as? NSNumber)?.intValue ?? s
                    let we = (w["endtime"] as? NSNumber)?.intValue ?? (ws + ((w["duration"] as? NSNumber)?.intValue ?? 250))
                    let part = (w["part"] as? Bool) ?? false
                    bw.append(LyricWord(t: txt, s: ws, e: max(ws + 40, we), p: part))
                    bgBuilt += txt + (part ? "" : " ")
                }
                if !bw.isEmpty { bgWords = bw }
            }
            let bgTrim = bgBuilt.trimmingCharacters(in: .whitespacesAndNewlines)
            lines.append(LyricLine(
                s: s, e: max(s + 200, e), text: trimmed,
                words: (isSyllable && words.count > 1) ? words : nil,
                bg: bgWords, bgText: bgTrim.isEmpty ? nil : bgTrim, right: opp
            ))
        }
        guard !lines.isEmpty else { return nil }
        let hasValidTimestamps = lines.contains { $0.s > 0 }
        let isStatic = kind.contains("static") || kind.contains("unsync") || !hasValidTimestamps
        if isStatic {
            let plainLines = lines.map { LyricLine(s: 0, e: 0, text: $0.text, words: nil, bg: nil, bgText: $0.bgText, right: $0.right) }
            return LyricsPayload(trackId: trackID, sync: "plain", source: "apple-music", lines: plainLines)
        }
        let hasWords = lines.contains { ($0.words?.count ?? 0) > 1 }
        return LyricsPayload(trackId: trackID, sync: hasWords ? "syllable" : "line", source: "apple-music", lines: lines)
    }

    private func fetchLRCLib(trackID: String, title: String, artist: String, album: String, duration: Double) async -> LyricsPayload? {
        func payloadFromObj(_ obj: [String: Any], maxDurDelta: Double) -> LyricsPayload? {
            let rDur = (obj["duration"] as? NSNumber)?.doubleValue ?? 0
            if duration > 10 && rDur > 10 && abs(rDur - duration) > maxDurDelta { return nil }
            if let synced = obj["syncedLyrics"] as? String, !synced.isEmpty {
                let lines = Self.parseLRC(synced)
                if !lines.isEmpty && lines.contains(where: { $0.s > 0 }) {
                    return LyricsPayload(trackId: trackID, sync: "line", source: "lrclib", lines: lines)
                }
            }
            if let plain = obj["plainLyrics"] as? String, !plain.isEmpty {
                let lines = plain.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .map { LyricLine(s: 0, e: 0, text: $0, words: nil, bg: nil, bgText: nil, right: false) }
                if !lines.isEmpty { return LyricsPayload(trackId: trackID, sync: "plain", source: "lrclib", lines: lines) }
            }
            return nil
        }

        if var c = URLComponents(string: "https://lrclib.net/api/get") {
            var q: [URLQueryItem] = [.init(name: "artist_name", value: artist), .init(name: "track_name", value: title)]
            if !album.isEmpty { q.append(.init(name: "album_name", value: album)) }
            if duration > 10 { q.append(.init(name: "duration", value: String(Int(duration.rounded())))) }
            c.queryItems = q
            if let url = c.url {
                var req = URLRequest(url: url)
                req.setValue("Sonoris/1.7 (https://github.com/jerryj6/sonoris)", forHTTPHeaderField: "User-Agent")
                if let (data, resp) = try? await session.data(for: req),
                   (resp as? HTTPURLResponse)?.statusCode == 200,
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let p = payloadFromObj(obj, maxDurDelta: 4.5), p.sync == "line" {
                    return p
                }
            }
        }
        // Fallback: /api/search picking the closest duration-matched synced LRC (avoids 3-10s edit/version shifts).
        guard var sc = URLComponents(string: "https://lrclib.net/api/search") else { return nil }
        sc.queryItems = [.init(name: "artist_name", value: artist), .init(name: "track_name", value: title)]
        guard let url = sc.url else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Sonoris/1.7 (https://github.com/jerryj6/sonoris)", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]], !arr.isEmpty else { return nil }
        let sorted = arr.sorted { a, b in
            let da = abs(((a["duration"] as? NSNumber)?.doubleValue ?? 0) - duration)
            let db = abs(((b["duration"] as? NSNumber)?.doubleValue ?? 0) - duration)
            let sa = (a["syncedLyrics"] as? String)?.isEmpty == false
            let sb = (b["syncedLyrics"] as? String)?.isEmpty == false
            if sa != sb { return sa }
            return da < db
        }
        for obj in sorted.prefix(4) {
            if let p = payloadFromObj(obj, maxDurDelta: 4.5), p.sync == "line" { return p }
        }
        for obj in sorted.prefix(2) {
            if let p = payloadFromObj(obj, maxDurDelta: 8.0) { return p }
        }
        return nil
    }

    private static func parseLRC(_ lrc: String) -> [LyricLine] {
        var raw: [(Int, String)] = []
        var offsetMs = 0
        let offRx = try? NSRegularExpression(pattern: #"^\[offset:\s*([+-]?\d+)\s*\]$"#, options: .caseInsensitive)
        let tagRx = try? NSRegularExpression(pattern: #"\[(\d+):(\d+)(?:\.(\d+))?\]"#)
        for line in lrc.components(separatedBy: .newlines) {
            let s = line.trimmingCharacters(in: .whitespaces)
            if s.isEmpty { continue }
            let nsRange = NSRange(s.startIndex..., in: s)
            if let om = offRx?.firstMatch(in: s, range: nsRange), let r1 = Range(om.range(at: 1), in: s), let v = Int(s[r1]) {
                offsetMs = max(-10_000, min(10_000, v))
                continue
            }
            guard let matches = tagRx?.matches(in: s, range: nsRange), !matches.isEmpty else { continue }
            guard let lastEnd = Range(matches.last!.range, in: s)?.upperBound else { continue }
            let text = String(s[lastEnd...]).trimmingCharacters(in: .whitespaces)
            if text.isEmpty { continue }
            for m in matches {
                guard let r1 = Range(m.range(at: 1), in: s), let r2 = Range(m.range(at: 2), in: s) else { continue }
                let mins = Int(s[r1]) ?? 0
                let secs = Int(s[r2]) ?? 0
                var fracMs = 0
                if let r3 = Range(m.range(at: 3), in: s) {
                    let f = String(s[r3])
                    if f.count == 2 { fracMs = (Int(f) ?? 0) * 10 }
                    else if f.count >= 3 { fracMs = Int(f.prefix(3)) ?? 0 }
                    else if f.count == 1 { fracMs = (Int(f) ?? 0) * 100 }
                }
                // Standard LRC [offset:+N]: positive shifts lyrics earlier (subtract offsetMs).
                let ts = max(0, mins * 60_000 + secs * 1000 + fracMs - offsetMs)
                raw.append((ts, text))
            }
        }
        raw.sort { $0.0 < $1.0 }
        return raw.enumerated().map { idx, item in
            let nextS = idx + 1 < raw.count ? raw[idx + 1].0 : (item.0 + 4000)
            return LyricLine(s: item.0, e: max(item.0 + 400, nextS), text: item.1, words: nil, bg: nil, bgText: nil, right: false)
        }
    }

    private static func cleanTitle(_ s: String) -> String {
        s.replacingOccurrences(of: #"\s*[\(\[](feat\.?|ft\.?|with|remaster|deluxe|radio edit).*?[\)\]]"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanArtist(_ s: String) -> String {
        s.replacingOccurrences(of: #"\s+(feat\.?|ft\.?|featuring|&|,)\s+.*$"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func hashHex(_ s: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h ^= UInt64(b); h &*= 0x100000001b3 }
        return String(format: "%016llx", h)
    }

    /// Demo-mode syllable-synced sample lyrics (zero real library leakage) for offline UI verification.
    private static func demoLyrics(trackID: String, title: String) -> LyricsPayload {
        func line(_ s: Int, _ words: [(String, Int)], right: Bool = false) -> LyricLine {
            var cur = s
            var ws: [LyricWord] = []
            for (t, dur) in words {
                ws.append(LyricWord(t: t, s: cur, e: cur + dur, p: false))
                cur += dur
            }
            return LyricLine(s: s, e: cur, text: words.map(\.0).joined(separator: " "), words: ws, bg: nil, bgText: nil, right: right)
        }
        var lines: [LyricLine] = [
            line(0,     [("If",280),("you",220),("wanna",340),("run",300),("away",440),("with",260),("me",460)]),
            line(2600,  [("I",240),("know",320),("a",180),("galaxy",680),("and",240),("I",220),("can",260),("take",340),("you",220),("for",240),("a",180),("ride",580)]),
            line(6500,  [("I",240),("had",280),("a",180),("premonition",720),("that",260),("we",240),("fell",340),("into",360),("a",180),("rhythm",560)]),
            line(10400, [("Where",300),("the",200),("music",480),("don't",320),("stop",380),("for",240),("life",640)]),
            line(13400, [("Glitter",460),("in",200),("the",200),("sky,",420),("glitter",460),("in",200),("my",260),("eyes",560)]),
            line(16600, [("Shining",480),("just",280),("the",200),("way",360),("I",220),("like",620)], right: true),
            line(19400, [("If",240),("you're",280),("feeling",440),("like",280),("you",220),("need",320),("a",180),("little",380),("bit",260),("of",200),("company",680)]),
            line(23200, [("You",260),("met",300),("me",260),("at",200),("the",200),("perfect",520),("time",680)]),
            line(67000, [("You",280),("want",320),("me,",340),("I",240),("want",320),("you,",320),("baby",620)]),
            line(70000, [("My",260),("sugarboo,",660),("I'm",280),("levitating",880)]),
            line(72600, [("The",220),("Milky",420),("Way,",420),("we're",300),("renegading",920)]),
            line(75500, [("Yeah,",340),("yeah,",340),("yeah,",340),("yeah,",340),("yeah",680)], right: true),
            line(78400, [("I",240),("got",280),("you,",360),("moonlight,",580),("you're",300),("my",280),("starlight",720)]),
            line(81600, [("I",240),("need",320),("you",260),("all",340),("night,",460),("come",300),("on,",260),("dance",420),("with",260),("me",620)]),
            line(85200, [("I'm",320),("levitating",980)])
        ]
        lines[9].bg = [LyricWord(t: "(levitating)", s: 71000, e: 72100, p: false)]
        lines[9].bgText = "(levitating)"
        return LyricsPayload(trackId: trackID, sync: "syllable", source: "demo (\(title))", lines: lines)
    }
}
