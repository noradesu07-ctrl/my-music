import Foundation

/// ローカル生成プレイリスト（Daily Mix / Discover Weekly / daylist / On Repeat）
struct GeneratedMix: Identifiable, Hashable {
    var id: String
    var title: String
    var reason: String          // 「〇〇を聴いたから」等の生成根拠
    var iconName: String
    var hue: Double
    var tracks: [Track]
    /// ライブラリ外のおすすめ曲を混ぜ済みか（falseはローカル生成のみ）
    var enriched: Bool = false
    /// 新規曲取得の種にする曲（よく聴く曲）
    var seedTracks: [Track] = []
}

/// 聴取統計（Listening stats / Wrapped）
struct ListeningStats {
    var totalSeconds30d: Double = 0
    var playCount30d: Int = 0
    var totalSecondsAll: Double = 0
    var playCountAll: Int = 0
    var uniqueArtists30d: Int = 0
    var activeDays30d: Int = 0
    var topTracks4w: [(track: Track, count: Int, seconds: Double)] = []
    var topArtists4w: [(artist: String, count: Int, seconds: Double)] = []
    var topTracksYear: [(track: Track, count: Int, seconds: Double)] = []
    var topArtistsYear: [(artist: String, count: Int, seconds: Double)] = []
    var year: Int = Calendar.current.component(.year, from: Date())
    var totalSecondsYear: Double = 0
    var playCountYear: Int = 0
    var isEmpty: Bool { playCountAll == 0 }
}

/// 履歴＋ライブラリから推薦をローカル生成する。
/// 通信（YTM関連曲）は呼び出し側が足す。ここは純関数だけ。
enum RecommendationService {

    // MARK: - 決定的シャッフル（日/週シードで安定させる）
    private struct SeededRNG: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            // SplitMix64
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    private static func seed(_ string: String) -> UInt64 {
        var hash: UInt64 = 1469598103934665603
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return hash
    }

    private static func seededShuffle<T>(_ items: [T], seedString: String) -> [T] {
        var rng = SeededRNG(state: seed(seedString))
        return items.shuffled(using: &rng)
    }

    private static func dayKey(_ date: Date = Date()) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return "\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)"
    }

    private static func weekKey(_ date: Date = Date()) -> String {
        let c = Calendar.current.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
        return "\(c.yearForWeekOfYear ?? 0)-W\(c.weekOfYear ?? 0)"
    }

    // MARK: - スコアリング
    /// 履歴（直近30日を重く）＋再生回数＋お気に入りから曲スコアを作る
    private static func scores(tracks: [Track], history: [PlayHistoryEntry]) -> [UUID: Double] {
        var result: [UUID: Double] = [:]
        let cutoff = Date().addingTimeInterval(-30 * 24 * 3600)
        for entry in history {
            guard let id = entry.trackID else { continue }
            let weight = entry.playedAt >= cutoff ? 3.0 : 1.0
            result[id, default: 0] += weight * (0.5 + entry.completionRate)
        }
        for track in tracks {
            result[track.id, default: 0] += Double(track.playCount) * 0.5
            if track.liked { result[track.id, default: 0] += 2 }
        }
        return result
    }

    /// アーティスト別の聴取量（履歴ベース、直近90日）
    static func artistWeights(history: [PlayHistoryEntry]) -> [(artist: String, weight: Double)] {
        let cutoff = Date().addingTimeInterval(-90 * 24 * 3600)
        var weights: [String: Double] = [:]
        for entry in history where entry.playedAt >= cutoff && !entry.artist.isEmpty {
            weights[entry.artist, default: 0] += 0.5 + entry.completionRate
        }
        return weights.sorted { $0.value > $1.value }
            .map { (artist: $0.key, weight: $0.value) }
    }

    // MARK: - Daily Mix（よく聴くアーティストごとに最大3本）
    static func dailyMixes(tracks: [Track], history: [PlayHistoryEntry]) -> [GeneratedMix] {
        guard !tracks.isEmpty, !history.isEmpty else { return [] }
        let score = scores(tracks: tracks, history: history)
        let topArtists = artistWeights(history: history).prefix(3).map(\.artist)
        guard !topArtists.isEmpty else { return [] }
        var mixes: [GeneratedMix] = []
        for (index, artist) in topArtists.enumerated() {
            let own = tracks.filter { $0.artist == artist }
            let genres = Set(own.map(\.genre).filter { !$0.isEmpty })
            let related = tracks.filter { track in
                track.artist != artist
                    && (!genres.isEmpty && genres.contains(track.genre)
                        || (score[track.id] ?? 0) > 0)
            }
            let pool = own + related
            guard pool.count >= 3 else { continue }
            let poolSorted: [Track] = pool.sorted { (lhs: Track, rhs: Track) -> Bool in
                let left: Double = score[lhs.id] ?? 0
                let right: Double = score[rhs.id] ?? 0
                return left > right
            }
            let ordered = seededShuffle(
                poolSorted,
                seedString: "daily-\(dayKey())-\(artist)")
            // 先頭はそのアーティストの曲を置く
            var list = Array(ordered.prefix(30))
            if let firstOwn = list.firstIndex(where: { $0.artist == artist }), firstOwn > 0 {
                list.swapAt(0, firstOwn)
            }
            mixes.append(GeneratedMix(
                id: "daily-\(index)-\(artist)",
                title: "Daily Mix \(index + 1)",
                reason: "「\(artist)」をよく聴いているから",
                iconName: "sun.max.fill",
                hue: list.first?.hue ?? 0.35,
                tracks: list,
                seedTracks: Array(poolSorted.filter { $0.artist == artist }.prefix(3))))
        }
        return mixes
    }

    // MARK: - Discover Weekly（最近聴いていない曲中心。YTM関連は呼び出し側で追加）
    static func discoverWeeklyLocal(tracks: [Track], history: [PlayHistoryEntry]) -> GeneratedMix? {
        guard !tracks.isEmpty, !history.isEmpty else { return nil }
        let cutoff = Date().addingTimeInterval(-30 * 24 * 3600)
        let recentIDs = Set(history.filter { $0.playedAt >= cutoff }.compactMap(\.trackID))
        let fresh = tracks.filter { !recentIDs.contains($0.id) }
        let pool = fresh.count >= 5 ? fresh : tracks
        guard pool.count >= 3 else { return nil }
        let list = Array(seededShuffle(pool, seedString: "discover-\(weekKey())").prefix(30))
        let score = scores(tracks: tracks, history: history)
        let seeds = Array(tracks.sorted {
            (score[$0.id] ?? 0) > (score[$1.id] ?? 0)
        }.prefix(3))
        let topArtist = artistWeights(history: history).first?.artist
        return GeneratedMix(
            id: "discover-\(weekKey())",
            title: "Discover Weekly",
            reason: topArtist.map { "「\($0)」に近い、まだ聴いていない曲" }
                ?? "まだ聴いていない曲から",
            iconName: "sparkles",
            hue: 0.75,
            tracks: list,
            seedTracks: seeds)
    }

    // MARK: - daylist（時間帯×曜日）
    static func daylist(tracks: [Track], history: [PlayHistoryEntry],
                        date: Date = Date()) -> GeneratedMix? {
        guard !tracks.isEmpty, !history.isEmpty else { return nil }
        let calendar = Calendar.current
        let hour = calendar.component(.hour, from: date)
        let bucket: (name: String, hours: ClosedRange<Int>)
        switch hour {
        case 5...10: bucket = ("朝", 5...10)
        case 11...15: bucket = ("昼", 11...15)
        case 16...18: bucket = ("夕方", 16...18)
        case 19...23: bucket = ("夜", 19...23)
        default: bucket = ("深夜", 0...4)
        }
        // 同じ時間帯によく聴いた曲を優先
        var hourScore: [UUID: Double] = [:]
        for entry in history {
            guard let id = entry.trackID else { continue }
            let h = calendar.component(.hour, from: entry.playedAt)
            if bucket.hours.contains(h) {
                hourScore[id, default: 0] += 1 + entry.completionRate
            }
        }
        let score = scores(tracks: tracks, history: history)
        // 型推論タイムアウト回避のため、複合スコアを先に辞書へ畳んでから並べ替える
        var combined: [UUID: Double] = [:]
        combined.reserveCapacity(tracks.count)
        for track in tracks {
            let hourPart: Double = (hourScore[track.id] ?? 0) * 2
            let basePart: Double = score[track.id] ?? 0
            combined[track.id] = hourPart + basePart
        }
        let ranked: [Track] = tracks.sorted { (lhs: Track, rhs: Track) -> Bool in
            let left: Double = combined[lhs.id] ?? 0
            let right: Double = combined[rhs.id] ?? 0
            return left > right
        }
        guard ranked.count >= 3 else { return nil }
        let weekday = calendar.component(.weekday, from: date)
        let weekdayName = ["日曜", "月曜", "火曜", "水曜", "木曜", "金曜", "土曜"][weekday - 1]
        let list = Array(seededShuffle(Array(ranked.prefix(40)),
                                       seedString: "daylist-\(dayKey(date))-\(bucket.name)")
            .prefix(30))
        return GeneratedMix(
            id: "daylist-\(dayKey(date))-\(bucket.name)",
            title: "daylist",
            reason: "\(weekdayName)の\(bucket.name)に聴いている曲から",
            iconName: "clock.fill",
            hue: 0.55,
            tracks: list,
            seedTracks: Array(ranked.prefix(3)))
    }

    // MARK: - On Repeat（直近30日で繰り返し聴いた曲）
    static func onRepeat(tracks: [Track], history: [PlayHistoryEntry]) -> GeneratedMix? {
        let cutoff = Date().addingTimeInterval(-30 * 24 * 3600)
        var counts: [UUID: Int] = [:]
        var snapshots: [UUID: PlayHistoryEntry] = [:]
        for entry in history where entry.playedAt >= cutoff {
            let key = entry.trackID ?? entry.id
            counts[key, default: 0] += 1
            if snapshots[key] == nil { snapshots[key] = entry }
        }
        let repeated = counts.filter { $0.value >= 2 }
            .sorted { $0.value > $1.value }
        guard repeated.count >= 3 else { return nil }
        let list: [Track] = repeated.prefix(30).compactMap { pair in
            if let found = tracks.first(where: { $0.id == pair.key }) { return found }
            return snapshots[pair.key]?.snapshotTrack
        }
        guard list.count >= 3 else { return nil }
        return GeneratedMix(
            id: "on-repeat",
            title: "On Repeat",
            reason: "直近30日で繰り返し聴いた曲",
            iconName: "repeat",
            hue: 0.05,
            tracks: list)
    }

    // MARK: - 新規曲ブレンド（Daily Mix等をライブラリ並べ直しにしない）

    static func trackKey(_ track: Track) -> String {
        track.title.lowercased() + "\u{1}" + track.artist.lowercased()
    }

    /// 既知曲と新規曲を比率で混ぜる。先頭は既知曲（種アーティスト等）を置く。
    static func blend(known: [Track], fresh: [Track], total: Int = 30,
                      knownRatio: Double = 0.3, seedString: String) -> [Track] {
        let knownCount = min(known.count, max(1, Int((Double(total) * knownRatio).rounded())))
        let knownPart = Array(seededShuffle(known, seedString: seedString + "-known")
            .prefix(knownCount))
        let freshPart = Array(fresh.prefix(max(0, total - knownPart.count)))
        var result: [Track] = []
        var ki = 0, fi = 0
        // 既知1曲に対して新規2〜3曲のペースで交互に置く
        while ki < knownPart.count || fi < freshPart.count {
            if ki < knownPart.count { result.append(knownPart[ki]); ki += 1 }
            for _ in 0..<2 where fi < freshPart.count {
                result.append(freshPart[fi]); fi += 1
            }
        }
        return Array(result.prefix(total))
    }

    /// 種曲のYTMラジオからライブラリ外の曲を取り、既知3割・新規7割で混ぜる。
    /// 取得できなければnil（呼び出し側はローカル生成のまま・説明文で正直に出す）。
    static func enrich(_ mix: GeneratedMix, libraryTracks: [Track]) async -> GeneratedMix? {
        guard AppSettings.canFetchRecommendations, !mix.enriched else { return nil }
        let seeds = mix.seedTracks.isEmpty
            ? Array(mix.tracks.prefix(2)) : Array(mix.seedTracks.prefix(2))
        guard !seeds.isEmpty else { return nil }
        let libraryKeys = Set(libraryTracks.map(trackKey))
        var seen = Set<String>()
        var fresh: [Track] = []
        for seed in seeds {
            for track in await YouTubeMusicService.radioTracks(for: seed) {
                let key = trackKey(track)
                guard !libraryKeys.contains(key), seen.insert(key).inserted
                else { continue }
                fresh.append(track)
            }
            if fresh.count >= 25 { break }
        }
        guard fresh.count >= 5 else { return nil }
        var result = mix
        result.tracks = blend(known: mix.tracks, fresh: fresh,
                              seedString: mix.id + "-" + dayKey())
        result.enriched = true
        return result
    }

    // MARK: - Enhance候補（ローカル分）
    static func enhanceLocal(playlistTracks: [Track], tracks: [Track],
                             history: [PlayHistoryEntry]) -> [Track] {
        guard !playlistTracks.isEmpty else { return [] }
        let inPlaylist = Set(playlistTracks.map(\.id))
        let artists = Set(playlistTracks.map(\.artist))
        let genres = Set(playlistTracks.map(\.genre).filter { !$0.isEmpty })
        let score = scores(tracks: tracks, history: history)
        let candidates = tracks.filter { track in
            !inPlaylist.contains(track.id)
                && (artists.contains(track.artist)
                    || (!genres.isEmpty && genres.contains(track.genre)))
        }
        let sortedCandidates: [Track] = candidates.sorted { (lhs: Track, rhs: Track) -> Bool in
            let left: Double = score[lhs.id] ?? 0
            let right: Double = score[rhs.id] ?? 0
            return left > right
        }
        return Array(sortedCandidates.prefix(10))
    }

    // MARK: - 統計
    static func stats(tracks: [Track], history: [PlayHistoryEntry]) -> ListeningStats {
        var result = ListeningStats()
        guard !history.isEmpty else { return result }
        let calendar = Calendar.current
        let now = Date()
        let cutoff30 = now.addingTimeInterval(-30 * 24 * 3600)
        let cutoff4w = now.addingTimeInterval(-28 * 24 * 3600)
        let year = calendar.component(.year, from: now)
        result.year = year

        func trackKey(_ entry: PlayHistoryEntry) -> String {
            entry.title.lowercased() + "\u{1}" + entry.artist.lowercased()
        }
        var trackAgg4w: [String: (entry: PlayHistoryEntry, count: Int, seconds: Double)] = [:]
        var artistAgg4w: [String: (count: Int, seconds: Double)] = [:]
        var trackAggYear: [String: (entry: PlayHistoryEntry, count: Int, seconds: Double)] = [:]
        var artistAggYear: [String: (count: Int, seconds: Double)] = [:]
        var artists30 = Set<String>()
        var days30 = Set<Date>()

        for entry in history {
            let seconds = entry.listenedSeconds > 0
                ? entry.listenedSeconds
                : entry.duration * entry.completionRate
            result.totalSecondsAll += seconds
            result.playCountAll += 1
            if entry.playedAt >= cutoff30 {
                result.totalSeconds30d += seconds
                result.playCount30d += 1
                if !entry.artist.isEmpty { artists30.insert(entry.artist) }
                days30.insert(calendar.startOfDay(for: entry.playedAt))
            }
            if entry.playedAt >= cutoff4w {
                let key = trackKey(entry)
                var agg = trackAgg4w[key] ?? (entry, 0, 0)
                agg.count += 1; agg.seconds += seconds
                trackAgg4w[key] = agg
                if !entry.artist.isEmpty {
                    var a = artistAgg4w[entry.artist] ?? (0, 0)
                    a.count += 1; a.seconds += seconds
                    artistAgg4w[entry.artist] = a
                }
            }
            if calendar.component(.year, from: entry.playedAt) == year {
                result.totalSecondsYear += seconds
                result.playCountYear += 1
                let key = trackKey(entry)
                var agg = trackAggYear[key] ?? (entry, 0, 0)
                agg.count += 1; agg.seconds += seconds
                trackAggYear[key] = agg
                if !entry.artist.isEmpty {
                    var a = artistAggYear[entry.artist] ?? (0, 0)
                    a.count += 1; a.seconds += seconds
                    artistAggYear[entry.artist] = a
                }
            }
        }
        result.uniqueArtists30d = artists30.count
        result.activeDays30d = days30.count

        func resolve(_ entry: PlayHistoryEntry) -> Track {
            if let id = entry.trackID, let found = tracks.first(where: { $0.id == id }) {
                return found
            }
            return entry.snapshotTrack
        }
        result.topTracks4w = trackAgg4w.values
            .sorted { (lhs, rhs) -> Bool in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.seconds > rhs.seconds
            }
            .prefix(10)
            .map { (track: resolve($0.entry), count: $0.count, seconds: $0.seconds) }
        result.topArtists4w = artistAgg4w
            .map { (artist: $0.key, count: $0.value.count, seconds: $0.value.seconds) }
            .sorted { (lhs, rhs) -> Bool in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.seconds > rhs.seconds
            }
            .prefix(10).map { $0 }
        result.topTracksYear = trackAggYear.values
            .sorted { (lhs, rhs) -> Bool in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.seconds > rhs.seconds
            }
            .prefix(10)
            .map { (track: resolve($0.entry), count: $0.count, seconds: $0.seconds) }
        result.topArtistsYear = artistAggYear
            .map { (artist: $0.key, count: $0.value.count, seconds: $0.value.seconds) }
            .sorted { (lhs, rhs) -> Bool in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.seconds > rhs.seconds
            }
            .prefix(10).map { $0 }
        return result
    }

    /// 秒数を「3時間24分」形式に
    static func durationText(_ seconds: Double) -> String {
        let total = Int(seconds)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours > 0 { return "\(hours)時間\(minutes)分" }
        if minutes > 0 { return "\(minutes)分" }
        return "\(total)秒"
    }
}
