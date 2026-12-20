import Foundation
import CryptoKit

struct FetchedLyrics: Codable {
    var synced: [LyricLine] = []
    var plain: String = ""
    var source: String = ""
    var isEmpty: Bool { synced.isEmpty && plain.isEmpty }
}

/// 歌詞のディスクキャッシュ（videoID、無ければ曲名+アーティストがキー）。
/// 取得済みは次回即表示、見つからなかった記録は1日だけ保持して
/// 重い取得先への再試行を繰り返さない。
enum LyricsDiskCache {
    private struct Entry: Codable {
        var lyrics: FetchedLyrics
        var savedAt: Date
    }
    private static var directory: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LyricsCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    static func key(videoID: String?, title: String, artist: String) -> String {
        if let videoID, !videoID.isEmpty { return "yt:" + videoID }
        return "meta:" + UnifiedSearch.normalize(title) + "|" + UnifiedSearch.normalize(artist)
    }
    private static func fileURL(for key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(hex + ".json")
    }
    /// nil=未キャッシュ。空のFetchedLyrics=「見つからなかった」記録（1日有効）
    static func load(key: String) -> FetchedLyrics? {
        guard let data = try? Data(contentsOf: fileURL(for: key)),
              let entry = try? JSONDecoder().decode(Entry.self, from: data)
        else { return nil }
        let age = Date().timeIntervalSince(entry.savedAt)
        if entry.lyrics.isEmpty, age > 24 * 3600 { return nil }
        if age > 180 * 24 * 3600 { return nil }
        return entry.lyrics
    }
    static func store(_ lyrics: FetchedLyrics, key: String) {
        let entry = Entry(lyrics: lyrics, savedAt: Date())
        guard let data = try? JSONEncoder().encode(entry) else { return }
        let url = fileURL(for: key)
        Task.detached(priority: .utility) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

/// LRCLIB → LiriQo(full=1, QQ/PetitLyrics等) の順に取得。
/// lyrics.ovhは邦楽でほぼ当たらず約6秒待たされる実測のため使わない。
enum LyricsService {
    /// 接続を使い回す共有セッション（毎回新規生成だとTLS握手からやり直しになる）
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.httpAdditionalHeaders = [
            "User-Agent": "MyMusic/1.0 (personal iOS app)",
            "X-Client-ID": "mymusic-ios-personal",
        ]
        return URLSession(configuration: config)
    }()

    /// 直列チェーン（取り込み用）。全体で約30秒を上限に打ち切る。
    /// 再生時の高速取得はPlayerManager側の並行レースを使う。
    static func fetch(title: String, artist: String, album: String = "",
                      duration: Double = 0,
                      onStatus: ((String) -> Void)? = nil) async -> FetchedLyrics {
        let deadline = Date().addingTimeInterval(30)
        onStatus?("LRCLIBで探してる…")
        if let r = await fetchLRCLIB(title: title, artist: artist, album: album, duration: duration),
           !r.isEmpty { return r }
        let stripped = stripTitleVariant(title)
        if stripped != title, Date() < deadline {
            if let r = await fetchLRCLIB(title: stripped, artist: artist, album: album, duration: duration),
               !r.isEmpty { return r }
        }
        guard Date() < deadline else { return FetchedLyrics() }
        onStatus?("LiriQo（QQ Music / PetitLyrics等）で探してる…少し時間がかかるよ")
        // LiriQoは最後の砦。タイトル変種がある時は変種側で1回だけ引く
        let liriTitle = stripped != title ? stripped : title
        if let r = await fetchLiriQo(title: liriTitle, artist: artist, duration: duration),
           !r.isEmpty { return r }
        return FetchedLyrics()
    }

    // MARK: - LRCLIB
    private struct LRCLIBItem: Decodable {
        let trackName: String?
        let artistName: String?
        let duration: Double?
        let plainLyrics: String?
        let syncedLyrics: String?
    }

    static func fetchLRCLIB(title: String, artist: String, album: String,
                                    duration: Double) async -> FetchedLyrics? {
        // exact get
        var comps = URLComponents(string: "https://lrclib.net/api/get")!
        comps.queryItems = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "album_name", value: album),
            URLQueryItem(name: "duration", value: duration > 0 ? String(Int(duration.rounded())) : ""),
        ]
        if let item = await getJSON(comps.url!, as: LRCLIBItem.self, timeout: 6),
           durationMatches(item.duration, duration),
           let r = convert(item, source: "LRCLIB"), !r.isEmpty { return r }
        // search fallback
        var search = URLComponents(string: "https://lrclib.net/api/search")!
        search.queryItems = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist),
        ]
        guard let items = await getJSON(search.url!, as: [LRCLIBItem].self, timeout: 6), !items.isEmpty else { return nil }
        let sorted = items.sorted { a, b in
            let aSync = (a.syncedLyrics?.isEmpty == false) ? 0 : 1
            let bSync = (b.syncedLyrics?.isEmpty == false) ? 0 : 1
            if aSync != bSync { return aSync < bSync }
            return abs((a.duration ?? 0) - duration) < abs((b.duration ?? 0) - duration)
        }
        for item in sorted where durationMatches(item.duration, duration) {
            if let r = convert(item, source: "LRCLIB"), !r.isEmpty { return r }
        }
        return nil
    }

    /// 誤マッチ防止：曲長が10秒以上違う候補は別バージョンとして弾く
    private static func durationMatches(_ candidate: Double?, _ duration: Double) -> Bool {
        guard duration > 0, let candidate, candidate > 0 else { return true }
        return abs(candidate - duration) <= 10
    }

    private static func convert(_ item: LRCLIBItem, source: String) -> FetchedLyrics? {
        let synced = item.syncedLyrics.map { parseLRC($0) } ?? []
        var plain = item.plainLyrics ?? ""
        if synced.count >= 5 {
            plain = synced.map(\.text).joined(separator: "\n")
        }
        let cleaned = clean(plain: plain, synced: synced)
        guard !cleaned.synced.isEmpty || !cleaned.plain.isEmpty else { return nil }
        return FetchedLyrics(synced: cleaned.synced, plain: cleaned.plain, source: source)
    }

    // MARK: - LiriQo
    private struct LiriQoResponse: Decodable {
        struct Timed: Decodable {
            let text: String?
            let start: Double?   // ms
            let end: Double?
            let isInstrumental: Bool?
        }
        struct TrackItem: Decodable {
            let provider: String?
            let syncLevel: String?
            let plain: String?
            let timed: [Timed]?
        }
        let primary: TrackItem?
        let tracks: [TrackItem]?
    }

    static func fetchLiriQo(title: String, artist: String, duration: Double) async -> FetchedLyrics? {
        func score(_ t: LiriQoResponse.TrackItem) -> Int {
            var s = 0
            if let timed = t.timed, !timed.isEmpty { s += 100 }
            switch t.syncLevel {
            case "word", "syllable", "character": s += 30
            case "line": s += 20
            default: break
            }
            let p = t.provider ?? ""
            if p.hasPrefix("qq") { s += 2 }
            if p.hasPrefix("petit") { s += 1 }
            return s
        }
        // duration有無で2回引く旧方式は重複リクエストになるため1回だけ。
        // full=1は実測約13秒と重いので上限20秒で打ち切る
        var comps = URLComponents(string: "https://api.liriqo-alfarrizi.my.id/v1/lyrics")!
        var items = [
            URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "artist", value: artist),
            URLQueryItem(name: "full", value: "1"),
        ]
        if duration > 0 {
            items.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded()))))
        }
        comps.queryItems = items
        guard let resp = await getJSON(comps.url!, as: LiriQoResponse.self, timeout: 20)
        else { return nil }
        var candidates = resp.tracks ?? []
        if let p = resp.primary { candidates.append(p) }
        guard !candidates.isEmpty else { return nil }
        let best = candidates.max { score($0) < score($1) }!
        if let r = convert(best), !r.isEmpty { return r }
        return nil
    }

    private static func convert(_ item: LiriQoResponse.TrackItem) -> FetchedLyrics? {
        var synced: [LyricLine] = []
        if let timed = item.timed {
            let entries = timed.filter {
                ($0.isInstrumental != true) && !($0.text ?? "").trimmingCharacters(in: .whitespaces).isEmpty
            }
            if entries.count > 120 {
                // 単語同期 → 行にグループ化（ギャップ1.2秒 or 42文字+250ms）
                var lineText = ""
                var lineStart = 0.0
                var prevEnd = 0.0
                for e in entries {
                    let start = (e.start ?? 0) / 1000.0
                    let end = (e.end ?? e.start ?? 0) / 1000.0
                    let gap = start - prevEnd
                    if !lineText.isEmpty, gap >= 1.2 || (lineText.count >= 42 && gap >= 0.25) {
                        synced.append(LyricLine(time: lineStart, text: lineText))
                        lineText = ""
                    }
                    if lineText.isEmpty { lineStart = start }
                    let word = e.text ?? ""
                    if !lineText.isEmpty,
                       lineText.last?.isASCII == true, word.first?.isASCII == true {
                        lineText += " "
                    }
                    lineText += word
                    prevEnd = end
                }
                if !lineText.isEmpty { synced.append(LyricLine(time: lineStart, text: lineText)) }
            } else {
                synced = entries.map {
                    LyricLine(time: ($0.start ?? 0) / 1000.0,
                              text: ($0.text ?? "").trimmingCharacters(in: .whitespaces))
                }
            }
        }
        var plain = item.plain ?? ""
        if synced.count >= 5 {
            plain = synced.map(\.text).joined(separator: "\n")
        }
        let cleaned = clean(plain: plain, synced: synced)
        guard !cleaned.synced.isEmpty || !cleaned.plain.isEmpty else { return nil }
        return FetchedLyrics(synced: cleaned.synced, plain: cleaned.plain,
                             source: "LiriQo(\(item.provider ?? "?"))")
    }

    // MARK: - 共通
    private static func getJSON<T: Decodable>(_ url: URL, as type: T.Type,
                                               timeout: Double = 20) async -> T? {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    static func parseLRC(_ text: String) -> [LyricLine] {
        var result: [LyricLine] = []
        for raw in text.split(separator: "\n") {
            let line = String(raw)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let stamp = line[line.index(after: line.startIndex)..<close]
            let parts = stamp.split(separator: ":")
            guard parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) else { continue }
            let body = String(line[line.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            if !body.isEmpty {
                result.append(LyricLine(time: m * 60 + s, text: body))
            }
        }
        return result.sorted { $0.time < $1.time }
    }

    static func toLRC(_ lines: [LyricLine]) -> String {
        lines.map { line in
            let m = Int(line.time) / 60
            let s = line.time - Double(m * 60)
            return String(format: "[%02d:%05.2f]%@", m, s, line.text)
        }.joined(separator: "\n")
    }

    /// 先頭クレジット行（作詞/作曲/詞：/曲：等）と中国語訳混入行を除去
    static func clean(plain: String, synced: [LyricLine]) -> (plain: String, synced: [LyricLine]) {
        func isCredit(_ line: String) -> Bool {
            let t = line.trimmingCharacters(in: .whitespaces)
            let prefixes = ["作詞", "作曲", "編曲", "詞：", "詞:", "曲：", "曲:", "歌：", "歌:",
                            "Lyrics by", "Music by", "Written by", "Composed by", "Arranged by",
                            "词：", "词:", "编曲：", "编曲:", "作词", "作曲：", "作詞："]
            return prefixes.contains { t.hasPrefix($0) }
        }
        var lines = synced
        var checked = 0
        while checked < 3, let first = lines.first, isCredit(first.text) {
            lines.removeFirst(); checked += 1
        }
        var plainLines = plain.components(separatedBy: "\n")
        checked = 0
        while checked < 3, let first = plainLines.first,
              first.trimmingCharacters(in: .whitespaces).isEmpty || isCredit(first) {
            plainLines.removeFirst(); checked += 1
        }
        let cleanedPlain = plainLines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (cleanedPlain, lines)
    }

    static func stripTitleVariant(_ title: String) -> String {
        var s = title
        if let range = s.range(of: #"\s*[\(\（][^\)\）]*[\)\）]\s*$"#, options: .regularExpression) {
            s = String(s[..<range.lowerBound])
        }
        for marker in [" feat.", " featuring ", " with "] {
            if let range = s.range(of: marker, options: .caseInsensitive) {
                s = String(s[..<range.lowerBound])
            }
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - 埋め込み歌詞（ID3v2 SYLT / USLT）
    /// MP3ファイル内のSYLT（時間付き）/USLT（プレーン）を読む。無ければ空
    static func embeddedLyrics(fromFileAt url: URL) -> (synced: [LyricLine], plain: String) {
        guard let data = try? Data(contentsOf: url), data.count > 10,
              data[0] == 0x49, data[1] == 0x44, data[2] == 0x33 else {  // "ID3"
            return ([], "")
        }
        let major = data[3]
        let tagSize = (Int(data[6] & 0x7F) << 21) | (Int(data[7] & 0x7F) << 14)
            | (Int(data[8] & 0x7F) << 7) | Int(data[9] & 0x7F)
        var offset = 10
        let end = min(data.count, 10 + tagSize)
        var synced: [LyricLine] = []
        var plain = ""
        while offset + 10 <= end {
            let frameID = String(bytes: data[offset..<offset + 4], encoding: .ascii) ?? ""
            if frameID.trimmingCharacters(in: .whitespaces).isEmpty || data[offset] == 0 { break }
            let sizeBytes = data[offset + 4..<offset + 8]
            let frameSize: Int
            if major >= 4 {
                frameSize = sizeBytes.reduce(0) { ($0 << 7) | Int($1 & 0x7F) }
            } else {
                frameSize = sizeBytes.reduce(0) { ($0 << 8) | Int($1) }
            }
            let payloadStart = offset + 10
            guard frameSize > 0, payloadStart + frameSize <= data.count else { break }
            let payload = data[payloadStart..<payloadStart + frameSize]
            if frameID == "SYLT" {
                synced = parseSYLT(payload)
            } else if frameID == "USLT" {
                plain = parseUSLT(payload)
            }
            offset = payloadStart + frameSize
        }
        if plain.isEmpty, !synced.isEmpty {
            plain = synced.map(\.text).joined(separator: "\n")
        }
        let cleaned = clean(plain: plain, synced: synced)
        return (cleaned.synced, cleaned.plain)
    }

    private static func parseSYLT(_ payload: Data) -> [LyricLine] {
        // encoding(1) + language(3) + timestampFormat(1) + contentType(1) + descriptor + entries
        guard payload.count > 6 else { return [] }
        let encoding = payload[payload.startIndex]
        var pos = payload.startIndex + 6
        guard let descriptorEnd = nullTerminator(in: payload, from: pos, encoding: encoding)
        else { return [] }
        pos = descriptorEnd
        var lines: [LyricLine] = []
        while pos < payload.endIndex {
            guard let textEnd = nullTerminator(in: payload, from: pos, encoding: encoding)
            else { break }
            let text = decodeText(payload[pos..<textEnd - terminatorWidth(encoding)],
                                  encoding: encoding)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            pos = textEnd
            guard pos + 4 <= payload.endIndex else { break }
            let ms = payload[pos..<pos + 4].reduce(0) { ($0 << 8) | Int($1) }
            pos += 4
            if !text.isEmpty {
                lines.append(LyricLine(time: Double(ms) / 1000, text: text))
            }
        }
        return lines.sorted { $0.time < $1.time }
    }

    private static func parseUSLT(_ payload: Data) -> String {
        // encoding(1) + language(3) + descriptor + text
        guard payload.count > 4 else { return "" }
        let encoding = payload[payload.startIndex]
        let pos = payload.startIndex + 4
        guard let descriptorEnd = nullTerminator(in: payload, from: pos, encoding: encoding)
        else { return "" }
        return decodeText(payload[descriptorEnd..<payload.endIndex], encoding: encoding)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func terminatorWidth(_ encoding: UInt8) -> Int {
        (encoding == 1 || encoding == 2) ? 2 : 1
    }

    /// null終端の直後の位置を返す
    private static func nullTerminator(in data: Data, from start: Int, encoding: UInt8) -> Int? {
        let width = terminatorWidth(encoding)
        var i = start
        while i + width <= data.endIndex {
            if width == 1 {
                if data[i] == 0 { return i + 1 }
                i += 1
            } else {
                if data[i] == 0, data[i + 1] == 0 { return i + 2 }
                i += 2
            }
        }
        return nil
    }

    private static func decodeText(_ data: Data, encoding: UInt8) -> String {
        switch encoding {
        case 1:
            // UTF-16: BOMで判定。BOM無しは0バイトの位置でLE/BEを推定（既定LE）
            if data.count >= 2, data[data.startIndex] == 0xFF, data[data.startIndex + 1] == 0xFE {
                return String(data: data.dropFirst(2), encoding: .utf16LittleEndian) ?? ""
            }
            if data.count >= 2, data[data.startIndex] == 0xFE, data[data.startIndex + 1] == 0xFF {
                return String(data: data.dropFirst(2), encoding: .utf16BigEndian) ?? ""
            }
            var zeroEven = 0, zeroOdd = 0
            for (i, byte) in data.enumerated() where byte == 0 {
                if i % 2 == 0 { zeroEven += 1 } else { zeroOdd += 1 }
            }
            return String(data: data,
                          encoding: zeroEven > zeroOdd ? .utf16BigEndian : .utf16LittleEndian) ?? ""
        case 2: return String(data: data, encoding: .utf16BigEndian) ?? ""
        case 3: return String(data: data, encoding: .utf8) ?? ""
        default: return String(data: data, encoding: .isoLatin1) ?? ""
        }
    }
}
