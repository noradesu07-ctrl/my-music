import Foundation

/// YouTube MusicとQobuzの検索結果を統合：同じ曲は1件にまとめ、
/// 一番ヒットしてる曲が上に来るようスコア順に並べる。
enum UnifiedSearch {
    struct Result: Identifiable {
        var id: String
        var track: Track          // streamVideoIDとqobuzTrackID両方入り得る
        var qobuz: QobuzService.QTrack?
        var score: Double
        var badges: [String] {
            var b: [String] = []
            if track.qobuzTrackID != nil { b.append("FLAC") }
            if track.streamVideoID != nil { b.append("YTM") }
            return b
        }
    }

    static func merge(query: String,
                      ytm: [YouTubeMusicService.Song],
                      qobuz: [QobuzService.QTrack],
                      itunes: [MetadataCandidate],
                      libraryArtists: Set<String> = []) -> [Result] {
        var results: [Result] = []
        for (index, song) in ytm.enumerated() {
            results.append(Result(
                id: "ytm-\(song.videoID)", track: song.track, qobuz: nil,
                score: score(query: query, title: song.title, artist: song.artist,
                             album: song.album, rank: index, sourceBoost: 8)))
        }
        for (index, song) in qobuz.enumerated() {
            let s = score(query: query, title: song.title, artist: song.artist,
                          album: song.album, rank: index, sourceBoost: 12)
                + min(song.popularity, 100) * 0.05
            // 同じ曲がYTM側にあれば合体（表示は日本語タイトル優先、音源はFLAC）
            if let i = results.firstIndex(where: { sameSong($0.track, song) }) {
                results[i].track.qobuzTrackID = song.id
                results[i].qobuz = song
                if !hasJapanese(results[i].track.title), hasJapanese(song.title) {
                    results[i].track.title = song.title
                }
                if results[i].track.artworkURLString == nil {
                    results[i].track.artworkURLString = song.artworkURL?.absoluteString
                }
                results[i].score = max(results[i].score, s) + 15  // 両方にある＝本物度高い
            } else {
                results.append(Result(id: "qbz-\(song.id)", track: song.track,
                                      qobuz: song, score: s))
            }
        }
        // iTunes日本ストアの順位＝日本の知名度として強く効かせる
        // （例: "Gamble"単体でも清水翔太が1位に来る）
        let jpGenres = ["J-Pop", "アニメ", "演歌", "歌謡曲"]
        for result in results.indices {
            let t = results[result].track
            if let rank = itunes.firstIndex(where: {
                similar($0.title, t.title) && (similar($0.artist, t.artist)
                    || QobuzService.romaji($0.artist) == QobuzService.romaji(t.artist))
            }) {
                results[result].score += max(0, 70 - Double(rank) * 6)
                if jpGenres.contains(itunes[rank].genre) { results[result].score += 25 }
                if hasJapanese(itunes[rank].artist) {
                    results[result].score += 20
                    // 表示も日本語表記に寄せる
                    if !hasJapanese(results[result].track.artist) {
                        results[result].track.artist = itunes[rank].artist
                    }
                }
            }
            // ライブラリにあるアーティストは好みとして優先
            if libraryArtists.contains(where: {
                similar($0, t.artist)
                    || QobuzService.romaji($0) == QobuzService.romaji(t.artist)
            }) { results[result].score += 30 }
        }
        return results.sorted { $0.score > $1.score }
    }

    private static func sameSong(_ track: Track, _ q: QobuzService.QTrack) -> Bool {
        guard similar(track.title, q.title) else { return false }
        let artistOK = similar(track.artist, q.artist)
            || QobuzService.romaji(track.artist) == QobuzService.romaji(q.artist)
            || QobuzService.romaji(track.artist).contains(QobuzService.romaji(q.artist))
            || QobuzService.romaji(q.artist).contains(QobuzService.romaji(track.artist))
        guard artistOK else { return false }
        if track.duration > 0, q.duration > 0, abs(track.duration - q.duration) > 6 {
            return false
        }
        return true
    }

    static func similar(_ a: String, _ b: String) -> Bool {
        let na = QobuzService.normalize(a), nb = QobuzService.normalize(b)
        if na == nb { return true }
        if QobuzService.romaji(a) == QobuzService.romaji(b) { return true }
        return !na.isEmpty && !nb.isEmpty && (na.contains(nb) || nb.contains(na))
    }

    private static func hasJapanese(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value)
            || (0x4E00...0x9FFF).contains($0.value) }
    }

    private static func score(query: String, title: String, artist: String,
                              album: String, rank: Int, sourceBoost: Double) -> Double {
        var s = sourceBoost + max(0, 30 - Double(rank) * 3)  // 元の順位＝人気度
        let q = QobuzService.normalize(query)
        let qr = QobuzService.romaji(query)
        let t = QobuzService.normalize(title), tr = QobuzService.romaji(title)
        let a = QobuzService.normalize(artist), ar = QobuzService.romaji(artist)
        if t == q || tr == qr { s += 60 }
        else if t.contains(q) || tr.contains(qr) { s += 40 }
        if a == q || ar == qr { s += 45 }
        else if a.contains(q) || ar.contains(qr) { s += 30 }
        // クエリの単語がタイトル・アーティストに散らばってても拾う
        for token in query.split(separator: " ") where token.count >= 2 {
            let n = QobuzService.normalize(String(token))
            let r = QobuzService.romaji(String(token))
            if t.contains(n) || tr.contains(r) { s += 12 }
            if a.contains(n) || ar.contains(r) { s += 10 }
            if QobuzService.normalize(album).contains(n) { s += 4 }
        }
        // 日本語クエリに日本語表記で当たってる曲を優先
        if hasJapanese(query), hasJapanese(title) || hasJapanese(artist) { s += 8 }
        // 日本のアーティスト/表記を強く優先（英語タイトルだけの検索でも邦楽が上）
        if hasJapanese(artist) { s += 35 }
        if hasJapanese(album) { s += 10 }
        // カラオケ/カバー/ライブ等の混入を下げる（クエリ自体にある場合は除く）
        for word in ["karaoke", "カラオケ", "cover", "カバー", "instrumental",
                     "off vocal", "live", "ライブ", "sped up", "nightcore"] {
            if (t.contains(QobuzService.normalize(word)) || tr.contains(word)),
               !q.contains(QobuzService.normalize(word)) { s -= 25 }
        }
        return s
    }
}
