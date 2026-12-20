import Foundation
import Network

/// YouTube Music InnerTube（WEB_REMIX）検索。未ログインで曲検索できる。
/// 非公式APIなので、クライアント識別子はここに集約して壊れたら直せる形にする。
enum YouTubeMusicService {
    private static let apiKey = "AIzaSyC9XL3ZjWddXya6X74dJoCTL-WEYFDNX30"
    private static let clientVersion = "1.20240101.01.00"
    /// 曲のみフィルタ（base64 protobuf）
    private static let songsParams = "EgWKAQIIAWoKEAkQBRAKEAMQBA=="

    struct Song: Identifiable, Hashable {
        var id: String { videoID }
        let videoID: String
        let title: String
        let artist: String
        let album: String
        let duration: Double
        let artworkURL: URL?
        var thumbnailURL: URL? = nil

        var track: Track {
            var t = Track(title: title, artist: artist, album: album,
                          duration: duration,
                          sourceURL: "https://www.youtube.com/watch?v=\(videoID)",
                          hue: Double(abs(videoID.hashValue) % 100) / 100.0)
            t.streamVideoID = videoID
            t.artworkURLString = artworkURL?.absoluteString
            return t
        }
    }

    // MARK: - キャッシュ（検索・詳細・歌詞。再検索/再登録を即時にする）
    private actor Cache {
        var searches: [String: [Song]] = [:]
        var details: [String: Details] = [:]
        var lyrics: [String: FetchedLyrics] = [:]
        func search(_ q: String) -> [Song]? { searches[q] }
        func setSearch(_ q: String, _ v: [Song]) { searches[q] = v }
        func detail(_ id: String) -> Details? { details[id] }
        func setDetail(_ id: String, _ v: Details) { details[id] = v }
        func lyric(_ id: String) -> FetchedLyrics? { lyrics[id] }
        func setLyric(_ id: String, _ v: FetchedLyrics) { lyrics[id] = v }
    }
    private static let cache = Cache()

    private static func post(endpoint: String, body: [String: Any],
                             clientName: String = "WEB_REMIX",
                             clientVersion version: String = clientVersion,
                             clientID: String = "67",
                             timeout: Double = 20) async throws -> Any {
        var comps = URLComponents(string: "https://music.youtube.com/youtubei/v1/\(endpoint)")!
        comps.queryItems = [URLQueryItem(name: "key", value: apiKey),
                            URLQueryItem(name: "prettyPrint", value: "false")]
        var request = URLRequest(url: comps.url!)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(clientID, forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(version, forHTTPHeaderField: "X-YouTube-Client-Version")
        request.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue("https://music.youtube.com/", forHTTPHeaderField: "Referer")
        var client: [String: Any] = ["clientName": clientName, "clientVersion": version,
                                     "hl": "ja", "gl": "JP"]
        if clientName == "ANDROID_MUSIC" { client["androidSdkVersion"] = 34 }
        var payload = body
        payload["context"] = ["client": client]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "MyMusic", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "YouTube Music通信に失敗しました"])
        }
        return try JSONSerialization.jsonObject(with: data)
    }

    static func searchSongs(query: String) async throws -> [Song] {
        if let hit = await cache.search(query) { return hit }
        let json = try await post(endpoint: "search",
                                  body: ["query": query, "params": songsParams])
        var items: [[String: Any]] = []
        collectRenderers(json, into: &items)
        var seen = Set<String>()
        let songs = items.compactMap { parse($0) }.filter { seen.insert($0.videoID).inserted }
        await cache.setSearch(query, songs)
        return songs
    }

    // MARK: - 曲詳細＋歌詞（登録時にそのまま持ってくる）
    struct Details {
        var title = ""
        var artist = ""
        var album = ""
        var year: Int? = nil
        var duration: Double = 0
        var artworkURL: URL? = nil
        var lyricsBrowseID: String? = nil
    }

    /// nextエンドポイントから公式タグ（曲名/アーティスト/アルバム/年/ジャケット）と
    /// 歌詞タブのbrowseIdを取得
    static func fetchDetails(videoID: String, timeout: Double = 20) async -> Details? {
        if let hit = await cache.detail(videoID) { return hit }
        guard let json = try? await post(endpoint: "next",
                                         body: ["videoId": videoID, "isAudioOnly": true],
                                         timeout: timeout)
        else { return nil }
        var details = Details()
        // 歌詞タブ
        if let tabs = findTabs(json) {
            for tab in tabs {
                guard let renderer = tab["tabRenderer"] as? [String: Any],
                      let endpoint = renderer["endpoint"] as? [String: Any],
                      let browse = endpoint["browseEndpoint"] as? [String: Any],
                      let browseID = browse["browseId"] as? String,
                      browseID.hasPrefix("MPLY") else { continue }
                details.lyricsBrowseID = browseID
            }
        }
        // 再生中曲の行
        if let row = findPlaylistRow(json, videoID: videoID) {
            details.title = runsText(row["title"])
            let byline = (row["longBylineText"] as? [String: Any])?["runs"] as? [[String: Any]] ?? []
            let parts = byline.compactMap { $0["text"] as? String }
                .filter { $0.trimmingCharacters(in: .whitespaces) != "•" && !$0.isEmpty }
            if parts.count > 0 { details.artist = parts[0] }
            if parts.count > 1 { details.album = parts[1] }
            for part in parts.dropFirst(2) {
                if let year = Int(part.filter(\.isNumber)), (1900...2100).contains(year) {
                    details.year = year
                }
            }
            details.duration = parseDuration(runsText(row["lengthText"])) ?? 0
            if let thumb = row["thumbnail"] as? [String: Any],
               let thumbs = thumb["thumbnails"] as? [[String: Any]],
               let urlString = thumbs.last?["url"] as? String {
                details.artworkURL = URL(string: urlString.replacingOccurrences(
                    of: #"=w\d+-h\d+"#, with: "=w1080-h1080", options: .regularExpression))
            }
        }
        guard !details.title.isEmpty || details.lyricsBrowseID != nil else { return nil }
        await cache.setDetail(videoID, details)
        return details
    }

    /// YouTube Music公式歌詞。ANDROID_MUSICクライアントだと時間付きで取れる
    /// （WEB_REMIXはプレーンのみ。2026-12実測）。無ければプレーンへフォールバック。
    static func fetchLyrics(videoID: String) async -> FetchedLyrics? {
        if let hit = await cache.lyric(videoID) { return hit }
        // ディスクキャッシュ（再起動後も即表示。空記録はここでは返さない）
        let diskKey = LyricsDiskCache.key(videoID: videoID, title: "", artist: "")
        if let disk = LyricsDiskCache.load(key: diskKey), !disk.isEmpty {
            await cache.setLyric(videoID, disk)
            return disk
        }
        guard let details = await fetchDetails(videoID: videoID, timeout: 8),
              let browseID = details.lyricsBrowseID else { return nil }
        var result: FetchedLyrics? = nil
        if let json = try? await post(endpoint: "browse", body: ["browseId": browseID],
                                      clientName: "ANDROID_MUSIC",
                                      clientVersion: "7.27.52", clientID: "21") {
            var lines: [LyricLine] = []
            collectTimedLyrics(json, into: &lines)
            lines = lines.filter { $0.text != "♪" && !$0.text.isEmpty }
                .sorted { $0.time < $1.time }
            if lines.count >= 3 {
                result = FetchedLyrics(synced: lines,
                                       plain: lines.map(\.text).joined(separator: "\n"),
                                       source: "YouTube Music")
            }
        }
        if result == nil,
           let json = try? await post(endpoint: "browse", body: ["browseId": browseID],
                                      timeout: 8) {
            var plain = ""
            collectPlainLyrics(json, into: &plain)
            if !plain.isEmpty {
                result = FetchedLyrics(synced: [], plain: plain, source: "YouTube Music")
            }
        }
        if let result {
            await cache.setLyric(videoID, result)
            LyricsDiskCache.store(result, key: diskKey)
        }
        return result
    }

    // MARK: - 曲ラジオ / Autoplay（RDAMVM）
    /// 曲ラジオのキュー取得。nextにplaylistId=RDAMVM<videoId>を渡すと
    /// 似た曲のプレイリストパネルが返る。先頭は種曲自身のことが多い。
    static func radioQueue(videoID: String) async -> [Song] {
        guard let json = try? await post(
            endpoint: "next",
            body: ["videoId": videoID,
                   "playlistId": "RDAMVM\(videoID)",
                   "isAudioOnly": true]) else { return [] }
        var rows: [[String: Any]] = []
        collectPlaylistRows(json, into: &rows)
        var seen = Set<String>()
        return rows.compactMap { parsePlaylistRow($0) }
            .filter { seen.insert($0.videoID).inserted }
    }

    /// 種曲（ローカル曲でも可）からラジオ曲リストを作る。
    /// streamVideoIDが無ければYTM検索で同じ曲を探して種にする。
    static func radioTracks(for track: Track) async -> [Track] {
        var seedID = track.streamVideoID
        if seedID == nil {
            let query = "\(track.artist) \(track.title)"
                .trimmingCharacters(in: .whitespaces)
            if let hit = try? await searchSongs(query: query), let first = hit.first {
                seedID = first.videoID
            }
        }
        guard let seedID else { return [] }
        let songs = await radioQueue(videoID: seedID)
        return songs.filter { $0.videoID != seedID }.map(\.track)
    }

    private static func collectPlaylistRows(_ object: Any,
                                            into rows: inout [[String: Any]]) {
        if let dict = object as? [String: Any] {
            if let row = dict["playlistPanelVideoRenderer"] as? [String: Any] {
                rows.append(row)
            }
            for value in dict.values { collectPlaylistRows(value, into: &rows) }
        } else if let array = object as? [Any] {
            for value in array { collectPlaylistRows(value, into: &rows) }
        }
    }

    private static func parsePlaylistRow(_ row: [String: Any]) -> Song? {
        guard let videoID = row["videoId"] as? String, !videoID.isEmpty
        else { return nil }
        let title = runsText(row["title"])
        guard !title.isEmpty else { return nil }
        // longBylineText: アーティスト • アルバム • 年
        let byline = (row["longBylineText"] as? [String: Any])?["runs"]
            as? [[String: Any]] ?? []
        let parts = byline.compactMap { $0["text"] as? String }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0 != "•" && !$0.isEmpty }
        var artist = "", album = ""
        if parts.count > 0 { artist = parts[0] }
        if parts.count > 1, Int(parts[1]) == nil { album = parts[1] }
        let duration = parseDuration(runsText(row["lengthText"])) ?? 0
        var artworkURL: URL? = nil
        if let urlString = findThumbnailURL(row) {
            artworkURL = URL(string: urlString.replacingOccurrences(
                of: #"=w\d+-h\d+"#, with: "=w1080-h1080",
                options: .regularExpression))
        }
        var song = Song(videoID: videoID, title: title, artist: artist,
                        album: album, duration: duration, artworkURL: artworkURL)
        song.thumbnailURL = artworkURL.flatMap {
            URL(string: $0.absoluteString.replacingOccurrences(
                of: "=w1080-h1080", with: "=w226-h226"))
        }
        return song
    }

    /// 行の中のどこにあっても thumbnails 配列から最大のURLを拾う
    /// （thumbnail / musicThumbnailRenderer 等、形が変わっても拾えるように）
    private static func findThumbnailURL(_ object: Any) -> String? {
        if let dict = object as? [String: Any] {
            if let thumbs = dict["thumbnails"] as? [[String: Any]],
               let url = thumbs.last?["url"] as? String, !url.isEmpty {
                return url
            }
            for value in dict.values {
                if let hit = findThumbnailURL(value) { return hit }
            }
        } else if let array = object as? [Any] {
            for value in array {
                if let hit = findThumbnailURL(value) { return hit }
            }
        }
        return nil
    }

    // MARK: - 検索サジェスト
    static func searchSuggestions(query: String) async -> [String] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty,
              let json = try? await post(
                endpoint: "music/get_search_suggestions",
                body: ["input": q]) else { return [] }
        var out: [String] = []
        collectSuggestions(json, into: &out)
        var seen = Set<String>()
        return out.filter { seen.insert($0.lowercased()).inserted }
            .filter { $0.localizedCaseInsensitiveCompare(q) != .orderedSame }
    }

    private static func collectSuggestions(_ object: Any, into out: inout [String]) {
        if let dict = object as? [String: Any] {
            if let renderer = dict["searchSuggestionRenderer"] as? [String: Any] {
                let text = runsText(renderer["suggestion"])
                if !text.isEmpty { out.append(text) }
            }
            for value in dict.values { collectSuggestions(value, into: &out) }
        } else if let array = object as? [Any] {
            for value in array { collectSuggestions(value, into: &out) }
        }
    }

    private static func runsText(_ value: Any?) -> String {
        guard let dict = value as? [String: Any],
              let runs = dict["runs"] as? [[String: Any]] else { return "" }
        return runs.compactMap { $0["text"] as? String }.joined()
    }

    private static func findTabs(_ object: Any) -> [[String: Any]]? {
        if let dict = object as? [String: Any] {
            if let tabs = dict["tabs"] as? [[String: Any]],
               tabs.contains(where: { ($0["tabRenderer"] as? [String: Any])?["endpoint"] != nil }) {
                return tabs
            }
            for value in dict.values { if let hit = findTabs(value) { return hit } }
        } else if let array = object as? [Any] {
            for value in array { if let hit = findTabs(value) { return hit } }
        }
        return nil
    }

    private static func findPlaylistRow(_ object: Any, videoID: String) -> [String: Any]? {
        if let dict = object as? [String: Any] {
            if let row = dict["playlistPanelVideoRenderer"] as? [String: Any],
               (row["videoId"] as? String) == videoID { return row }
            for value in dict.values {
                if let hit = findPlaylistRow(value, videoID: videoID) { return hit }
            }
        } else if let array = object as? [Any] {
            for value in array {
                if let hit = findPlaylistRow(value, videoID: videoID) { return hit }
            }
        }
        return nil
    }

    private static func collectTimedLyrics(_ object: Any, into lines: inout [LyricLine]) {
        if let dict = object as? [String: Any] {
            if let timed = dict["timedLyricsData"] as? [[String: Any]] {
                for entry in timed {
                    guard let text = entry["lyricLine"] as? String,
                          let cue = entry["cueRange"] as? [String: Any],
                          let start = cue["startTimeMilliseconds"] as? String,
                          let ms = Double(start) else { continue }
                    lines.append(LyricLine(time: ms / 1000,
                                           text: text.trimmingCharacters(in: .whitespaces)))
                }
                return
            }
            for value in dict.values { collectTimedLyrics(value, into: &lines) }
        } else if let array = object as? [Any] {
            for value in array { collectTimedLyrics(value, into: &lines) }
        }
    }

    private static func collectPlainLyrics(_ object: Any, into plain: inout String) {
        guard plain.isEmpty else { return }
        if let dict = object as? [String: Any] {
            if let shelf = dict["musicDescriptionShelfRenderer"] as? [String: Any] {
                plain = runsText(shelf["description"])
                return
            }
            for value in dict.values { collectPlainLyrics(value, into: &plain) }
        } else if let array = object as? [Any] {
            for value in array { collectPlainLyrics(value, into: &plain) }
        }
    }

    private static func collectRenderers(_ object: Any, into items: inout [[String: Any]]) {
        if let dict = object as? [String: Any] {
            if let renderer = dict["musicResponsiveListItemRenderer"] as? [String: Any] {
                items.append(renderer)
            }
            for value in dict.values { collectRenderers(value, into: &items) }
        } else if let array = object as? [Any] {
            for value in array { collectRenderers(value, into: &items) }
        }
    }

    private static func parse(_ r: [String: Any]) -> Song? {
        // videoId: overlayの再生ボタン、無ければ navigationEndpoint から
        var videoID: String? = nil
        if let overlay = r["overlay"] as? [String: Any],
           let thumb = overlay["musicItemThumbnailOverlayRenderer"] as? [String: Any],
           let content = thumb["content"] as? [String: Any],
           let button = content["musicPlayButtonRenderer"] as? [String: Any],
           let endpoint = button["playNavigationEndpoint"] as? [String: Any],
           let watch = endpoint["watchEndpoint"] as? [String: Any] {
            videoID = watch["videoId"] as? String
        }
        if videoID == nil, let endpoint = r["navigationEndpoint"] as? [String: Any],
           let watch = endpoint["watchEndpoint"] as? [String: Any] {
            videoID = watch["videoId"] as? String
        }
        guard let videoID, !videoID.isEmpty else { return nil }

        // flexColumns: [タイトル, "アーティスト • アルバム • 3:29", 再生回数]
        var columns: [String] = []
        if let flex = r["flexColumns"] as? [[String: Any]] {
            for column in flex {
                guard let renderer = column["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any],
                      let text = renderer["text"] as? [String: Any],
                      let runs = text["runs"] as? [[String: Any]] else { continue }
                columns.append(runs.compactMap { $0["text"] as? String }.joined())
            }
        }
        guard let title = columns.first, !title.isEmpty else { return nil }
        var artist = "", album = "", duration: Double = 0
        if columns.count > 1 {
            let parts = columns[1].components(separatedBy: " • ")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if let first = parts.first { artist = first }
            for part in parts.dropFirst() {
                if let seconds = parseDuration(part) {
                    duration = seconds
                } else if album.isEmpty {
                    album = part
                }
            }
        }
        // ジャケット（最大解像度を544pxへ拡大）
        var artworkURL: URL? = nil
        if let thumbnail = r["thumbnail"] as? [String: Any],
           let renderer = thumbnail["musicThumbnailRenderer"] as? [String: Any],
           let thumb = renderer["thumbnail"] as? [String: Any],
           let thumbs = thumb["thumbnails"] as? [[String: Any]],
           let urlString = thumbs.last?["url"] as? String {
            let big = urlString.replacingOccurrences(
                of: #"=w\d+-h\d+"#, with: "=w1080-h1080", options: .regularExpression)
            artworkURL = URL(string: big)
        }
        var song = Song(videoID: videoID, title: title, artist: artist,
                        album: album, duration: duration, artworkURL: artworkURL)
        song.thumbnailURL = artworkURL.flatMap {
            URL(string: $0.absoluteString.replacingOccurrences(
                of: "=w1080-h1080", with: "=w226-h226"))
        }
        return song
    }

    private static func parseDuration(_ text: String) -> Double? {
        let parts = text.split(separator: ":").map(String.init)
        guard parts.count == 2 || parts.count == 3,
              parts.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return nil }
        let values = parts.compactMap(Double.init)
        return values.reduce(0) { $0 * 60 + $1 }
    }
}

/// ネット接続状態（オフライン時はストリーミングをグレーアウト）
@MainActor
final class NetworkMonitor: ObservableObject {
    static let shared = NetworkMonitor()
    @Published var isOnline = true
    /// モバイル回線/従量制かどうか（音質設定の切替用）
    @Published var isExpensive = false
    private let monitor = NWPathMonitor()

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let expensive = path.isExpensive || path.usesInterfaceType(.cellular)
            UserDefaults.standard.set(expensive, forKey: "networkIsExpensive")
            Task { @MainActor in
                self?.isOnline = path.status == .satisfied
                self?.isExpensive = expensive
            }
        }
        monitor.start(queue: DispatchQueue(label: "network-monitor"))
    }
}
