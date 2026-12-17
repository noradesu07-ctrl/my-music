import Foundation

/// 検索統合 v0.33: Spotify検索（Web Player内部API・匿名トークン）の並びを
/// 主軸にする。公式Spotify Web APIは2026年2月以降Premium所有者の開発者
/// アプリ必須＋検索10件制限で使えないが、embedページの匿名トークンで
/// Web Playerそのもののランキングが引ける（2026-12-17実測、
/// SpotifySearchService参照）。Spotifyが取れない時は従来の
/// iTunes日本ストア主軸へ自動フォールバックする。
/// 再生用音源（Qobuz FLAC / YouTube Music）を同じ曲に紐付け、
/// タグ付け候補（ジャンル/年/番号）はiTunes JPから補う。
/// 主軸に無い曲は後ろにスコア順で続ける。
enum UnifiedSearch {
    struct Result: Identifiable {
        var id: String
        var track: Track
        var qobuz: QobuzService.QTrack?
        var apple: MetadataCandidate? = nil
        var score: Double
        var badges: [String] {
            var b: [String] = []
            if track.qobuzTrackID != nil { b.append("FLAC") }
            if track.streamVideoID != nil { b.append("YTM") }
            if b.isEmpty && track.streamURLString != nil { b.append("試聴") }
            return b
        }
    }

    static func merge(query: String,
                      ytm: [YouTubeMusicService.Song],
                      qobuz: [QobuzService.QTrack],
                      itunes: [MetadataCandidate],
                      spotify: [SpotifySearchService.STrack] = [],
                      libraryArtists: Set<String> = []) -> [Result] {
        var usedYTM = Set<String>()
        var usedQobuz = Set<String>()
        var results: [Result] = []

        // 1) Spotifyの並びそのまま（重複盤は先勝ちで除去）。
        //    Spotifyが空（取得失敗）の時は下のApple主軸がそのまま効く。
        var seenPrimary = Set<String>()
        var usedAppleIDs = Set<Int>()
        for (index, sp) in spotify.enumerated() {
            let key = QobuzService.normalize(sp.title) + "|"
                + QobuzService.romaji(sp.artist) + "|\(Int(sp.duration / 4))"
            if seenPrimary.contains(key) { continue }
            seenPrimary.insert(key)

            let song = bestMatch(in: ytm.filter { !usedYTM.contains($0.videoID) },
                                 title: sp.title, artist: sp.artist,
                                 duration: sp.duration) { ($0.title, $0.artist, $0.duration) }
            if let song { usedYTM.insert(song.videoID) }
            let q = bestMatch(in: qobuz.filter { !usedQobuz.contains($0.id) },
                              title: sp.title, artist: sp.artist,
                              duration: sp.duration) { ($0.title, $0.artist, $0.duration) }
            if let q { usedQobuz.insert(q.id) }
            // タグ候補（ジャンル/年/番号・試聴）はiTunes JPから補う
            let apple = bestMatch(in: itunes.filter { !usedAppleIDs.contains($0.trackId) },
                                  title: sp.title, artist: sp.artist,
                                  duration: sp.duration) { ($0.title, $0.artist, $0.duration) }
            if let apple { usedAppleIDs.insert(apple.trackId) }

            var track = song?.track ?? q?.track ?? spotifyTrack(sp)
            // 表示はSpotify表記を正とする
            track.title = sp.title
            track.artist = sp.artist
            if !sp.album.isEmpty { track.album = sp.album }
            if sp.duration > 0 { track.duration = sp.duration }
            if let apple {
                track.genre = apple.genre
                track.year = apple.year
                track.trackNumber = apple.trackNumber
                track.itunesTrackID = apple.trackId
            }
            if track.artworkURLString == nil || track.artworkURLString?.isEmpty == true {
                track.artworkURLString = sp.artworkURLString
                    ?? apple?.artworkURL?.absoluteString
            }
            if let song { track.streamVideoID = song.videoID }
            if let q { track.qobuzTrackID = q.id }
            if track.streamVideoID == nil && track.qobuzTrackID == nil {
                track.streamURLString = apple?.previewURL?.absoluteString
            } else {
                track.streamURLString = nil
            }
            results.append(Result(id: "sp-\(sp.uri)", track: track, qobuz: q,
                                  apple: apple, score: 1000 - Double(index) * 10))
        }

        // 2) Appleの並び（Spotify主軸時は、主軸に無かった曲だけ後ろに続ける。
        //    Spotifyが空の時はこれが主軸になる）
        for (index, apple) in itunes.enumerated() {
            if usedAppleIDs.contains(apple.trackId) { continue }
            let key = QobuzService.normalize(apple.title) + "|"
                + QobuzService.romaji(apple.artist) + "|\(Int(apple.duration / 4))"
            if seenPrimary.contains(key) { continue }
            seenPrimary.insert(key)

            let song = bestMatch(in: ytm.filter { !usedYTM.contains($0.videoID) },
                                 title: apple.title, artist: apple.artist,
                                 duration: apple.duration) { ($0.title, $0.artist, $0.duration) }
            if let song { usedYTM.insert(song.videoID) }
            let q = bestMatch(in: qobuz.filter { !usedQobuz.contains($0.id) },
                              title: apple.title, artist: apple.artist,
                              duration: apple.duration) { ($0.title, $0.artist, $0.duration) }
            if let q { usedQobuz.insert(q.id) }

            var track = song?.track ?? q?.track ?? appleTrack(apple)
            // 表示はApple表記（日本語タイトル・アーティスト名）を正とする
            track.title = apple.title
            track.artist = apple.artist
            if !apple.album.isEmpty { track.album = apple.album }
            if apple.duration > 0 { track.duration = apple.duration }
            // タグはiTunes JP検索結果そのまま持ち回す（取り込み時に再検索しない）
            track.genre = apple.genre
            track.year = apple.year
            track.trackNumber = apple.trackNumber
            track.itunesTrackID = apple.trackId
            // ジャケットは高解像度側（YTM/Qobuz）を優先、無ければApple
            if track.artworkURLString == nil || track.artworkURLString?.isEmpty == true,
               let art = apple.artworkURL { track.artworkURLString = art.absoluteString }
            if let song { track.streamVideoID = song.videoID }
            if let q { track.qobuzTrackID = q.id }
            if track.streamVideoID == nil && track.qobuzTrackID == nil {
                track.streamURLString = apple.previewURL?.absoluteString
            } else {
                track.streamURLString = nil
            }
            results.append(Result(id: "apple-\(apple.trackId)", track: track, qobuz: q, apple: apple,
                                  score: (spotify.isEmpty ? 1000 : 500) - Double(index) * 10))
        }

        // 3) 主軸に無かったYTM/Qobuz曲を後ろにスコア順で
        var rest: [Result] = []
        for (index, song) in ytm.enumerated() where !usedYTM.contains(song.videoID) {
            rest.append(Result(
                id: "ytm-\(song.videoID)", track: song.track, qobuz: nil,
                score: score(query: query, title: song.title, artist: song.artist,
                             rank: index, sourceBoost: 8, libraryArtists: libraryArtists)))
        }
        for (index, song) in qobuz.enumerated() where !usedQobuz.contains(song.id) {
            let s = score(query: query, title: song.title, artist: song.artist,
                          rank: index, sourceBoost: 12, libraryArtists: libraryArtists)
                + min(song.popularity, 100) * 0.05
            if let i = rest.firstIndex(where: { sameSong($0.track, song) }) {
                rest[i].track.qobuzTrackID = song.id
                rest[i].qobuz = song
                rest[i].score = max(rest[i].score, s) + 15
            } else {
                rest.append(Result(id: "qbz-\(song.id)", track: song.track, qobuz: song, score: s))
            }
        }
        rest.sort { $0.score > $1.score }
        return Array((results + rest).prefix(40))
    }

    /// 主軸（Spotify、無ければApple）上位曲で音源が紐付いていないものを
    /// 「アーティスト 曲名」で個別検索して補う（例: "Gamble"単体検索の
    /// YTM/Qobuz候補に清水翔太が入っていなくても、主軸1位から辿って見つける）。
    static func enrichMissing(primary: [(title: String, artist: String, duration: Double)],
                              ytm: [YouTubeMusicService.Song],
                              qobuz: [QobuzService.QTrack],
                              qobuzActive: Bool) async
        -> (ytm: [YouTubeMusicService.Song], qobuz: [QobuzService.QTrack]) {
        let top = Array(primary.prefix(12))
        let needYTM = top.filter { item in
            bestMatch(in: ytm, title: item.title, artist: item.artist,
                      duration: item.duration) { ($0.title, $0.artist, $0.duration) } == nil
        }
        let extraYTM = await withTaskGroup(of: YouTubeMusicService.Song?.self) { group in
            for item in needYTM {
                group.addTask {
                    let found = (try? await YouTubeMusicService.searchSongs(
                        query: "\(item.artist) \(item.title)")) ?? []
                    return bestMatch(in: found, title: item.title, artist: item.artist,
                                     duration: item.duration) {
                        ($0.title, $0.artist, $0.duration)
                    }
                }
            }
            var out: [YouTubeMusicService.Song] = []
            for await song in group { if let song { out.append(song) } }
            return out
        }

        var extraQobuz: [QobuzService.QTrack] = []
        if qobuzActive {
            let needQobuz = Array(primary.prefix(6)).filter { item in
                bestMatch(in: qobuz, title: item.title, artist: item.artist,
                          duration: item.duration) { ($0.title, $0.artist, $0.duration) } == nil
            }
            extraQobuz = await withTaskGroup(of: QobuzService.QTrack?.self) { group in
                for item in needQobuz {
                    group.addTask { await qobuzMatch(item) }
                }
                var out: [QobuzService.QTrack] = []
                for await track in group { if let track { out.append(track) } }
                return out
            }
        }
        return (extraYTM, extraQobuz)
    }

    @MainActor
    private static func qobuzMatch(
        _ item: (title: String, artist: String, duration: Double)
    ) async -> QobuzService.QTrack? {
        let found = (try? await QobuzService.shared.search(
            query: "\(item.artist) \(item.title)", limit: 10)) ?? []
        return bestMatch(in: found, title: item.title, artist: item.artist,
                         duration: item.duration) { ($0.title, $0.artist, $0.duration) }
    }

    private static func spotifyTrack(_ sp: SpotifySearchService.STrack) -> Track {
        var t = Track(title: sp.title, artist: sp.artist, album: sp.album,
                      duration: sp.duration,
                      hue: Double(abs(sp.uri.hashValue) % 100) / 100.0)
        t.artworkURLString = sp.artworkURLString
        return t
    }

    private static func appleTrack(_ apple: MetadataCandidate) -> Track {
        var t = Track(title: apple.title, artist: apple.artist, album: apple.album,
                      genre: apple.genre, year: apple.year,
                      trackNumber: apple.trackNumber, duration: apple.duration)
        t.artworkURLString = apple.artworkURL?.absoluteString
        t.itunesTrackID = apple.trackId
        t.streamURLString = apple.previewURL?.absoluteString
        return t
    }

    /// タイトル＋アーティスト＋長さで同一曲判定し、一番近いものを返す
    static func bestMatch<T>(in items: [T], title: String, artist: String,
                             duration: Double,
                             fields: (T) -> (String, String, Double)) -> T? {
        var best: (item: T, score: Double)? = nil
        for item in items {
            let (t, a, d) = fields(item)
            guard titleMatches(t, title), artistMatches(a, artist) else { continue }
            if duration > 0, d > 0, abs(d - duration) > 10 { continue }
            var s = 0.0
            if QobuzService.normalize(t) == QobuzService.normalize(title) { s += 40 }
            if QobuzService.romaji(a) == QobuzService.romaji(artist) { s += 30 }
            if duration > 0, d > 0 { s += max(0, 20 - abs(d - duration) * 2) }
            // カラオケ/カバー等の誤マッチを減点（主軸タイトル自体に含まれる時は除く）
            let nt = QobuzService.normalize(t)
            let nTitle = QobuzService.normalize(title)
            for word in ["karaoke", "カラオケ", "cover", "カバー", "instrumental",
                         "offvocal", "tribute", "トリビュート"] {
                let nw = QobuzService.normalize(word)
                if nt.contains(nw), !nTitle.contains(nw) { s -= 30 }
            }
            if best == nil || s > best!.score { best = (item, s) }
        }
        return best?.item
    }

    static func titleMatches(_ a: String, _ b: String) -> Bool {
        let na = QobuzService.normalize(a), nb = QobuzService.normalize(b)
        if na == nb { return true }
        if QobuzService.romaji(a) == QobuzService.romaji(b) { return true }
        // 部分一致は長さが近い時だけ（"Love"と"Love Story"を同一視しない）
        let (short, long) = na.count <= nb.count ? (na, nb) : (nb, na)
        return short.count >= 3 && long.contains(short)
            && Double(short.count) / Double(max(long.count, 1)) > 0.6
    }

    static func artistMatches(_ a: String, _ b: String) -> Bool {
        if QobuzService.normalize(a) == QobuzService.normalize(b) { return true }
        let ra = QobuzService.romaji(a), rb = QobuzService.romaji(b)
        if ra == rb { return true }
        return !ra.isEmpty && !rb.isEmpty && (ra.contains(rb) || rb.contains(ra))
    }

    private static func sameSong(_ track: Track, _ q: QobuzService.QTrack) -> Bool {
        titleMatches(track.title, q.title) && artistMatches(track.artist, q.artist)
            && (track.duration <= 0 || q.duration <= 0
                || abs(track.duration - q.duration) <= 6)
    }

    private static func hasJapanese(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value)
            || (0x4E00...0x9FFF).contains($0.value) }
    }

    private static func score(query: String, title: String, artist: String,
                              rank: Int, sourceBoost: Double,
                              libraryArtists: Set<String>) -> Double {
        var s = sourceBoost + max(0, 30 - Double(rank) * 3)
        let q = QobuzService.normalize(query)
        let t = QobuzService.normalize(title), tr = QobuzService.romaji(title)
        let a = QobuzService.normalize(artist), ar = QobuzService.romaji(artist)
        if t == q || tr == QobuzService.romaji(query) { s += 60 }
        else if t.contains(q) { s += 40 }
        if a == q || ar == QobuzService.romaji(query) { s += 45 }
        if hasJapanese(artist) { s += 35 }
        if libraryArtists.contains(where: { artistMatches($0, artist) }) { s += 30 }
        for word in ["karaoke", "カラオケ", "cover", "カバー", "instrumental",
                     "off vocal", "live", "ライブ", "sped up", "nightcore"] {
            if t.contains(QobuzService.normalize(word)),
               !q.contains(QobuzService.normalize(word)) { s -= 25 }
        }
        return s
    }
}
