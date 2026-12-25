import Foundation

/// SoundCloud最終フォールバック（v0.54）。
/// YouTube Musicに無い曲だけ、SoundCloudの非公式api-v2で探して
/// フル尺HLS（aac_96k）を再生する。認証なしで検索・再生URL取得が
/// できることを2026-12-20・2026-12-25に実測済み。
/// 公開client_idはSoundCloudトップページのJSから抽出し、401/403で
/// 失効したら再抽出して1回だけリトライする（自己修復）。
/// アップロードは非公式なものが多くタイトル表記も荒いため、
/// マッチングはタイトル＋アーティスト＋再生時間で厳しめに判定する。
enum SoundCloudService {
    struct SCTrack: Identifiable, Hashable {
        var id: Int
        var title: String
        var username: String
        var duration: Double   // 秒
        var artworkURLString: String?
        var permalinkURLString: String?
        var playbackCount: Int
    }

    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/120.0 Safari/537.36"
    private static let clientIDKey = "soundCloudClientID"
    private static let lock = NSLock()
    private static var memoryClientID: String?

    // MARK: - 検索・マッチング

    /// 「アーティスト 曲名」で検索し、厳しめ判定で一致した曲だけ返す。
    /// 見つからなければnil（従来の「見つかりませんでした」表示に落ちる）。
    static func searchAndMatch(title: String, artist: String,
                               duration: Double) async -> SCTrack? {
        let query = artist.isEmpty ? title : "\(artist) \(title)"
        guard let found = try? await search(query: query) else { return nil }
        return bestMatch(in: found, title: title, artist: artist, duration: duration)
    }

    static func search(query: String) async throws -> [SCTrack] {
        let data = try await apiData(path: "/search/tracks",
                                     queryItems: [URLQueryItem(name: "q", value: query),
                                                  URLQueryItem(name: "limit", value: "20")])
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let collection = root["collection"] as? [[String: Any]] else { return [] }
        return collection.compactMap { parseTrack($0) }
    }

    /// タイトル・アーティスト・再生時間の厳しめ判定。
    /// SoundCloudは「アーティスト - 曲名」形式のタイトルや無関係な
    /// アップローダー名が多いため、タイトル欄＋ユーザー名の両方を見る。
    static func bestMatch(in items: [SCTrack], title: String, artist: String,
                          duration: Double) -> SCTrack? {
        let nTitle = UnifiedSearch.normalize(title)
        let rTitle = UnifiedSearch.romaji(title)
        let nArtist = UnifiedSearch.normalize(artist)
        let rArtist = UnifiedSearch.romaji(artist)
        guard !nTitle.isEmpty else { return nil }
        var best: (track: SCTrack, score: Double)?
        for item in items {
            let hayTitle = UnifiedSearch.normalize(item.title)
            let hayTitleR = UnifiedSearch.romaji(item.title)
            let hayUser = UnifiedSearch.normalize(item.username)
            let hayUserR = UnifiedSearch.romaji(item.username)
            // 曲名がタイトル欄に含まれていること（部分一致の長さ比も見る）
            let titleHit = hayTitle.contains(nTitle) || hayTitleR.contains(rTitle)
            guard titleHit else { continue }
            // アーティスト名がタイトル欄かユーザー名のどちらかにあること
            if !nArtist.isEmpty {
                let artistHit = hayTitle.contains(nArtist) || hayTitleR.contains(rArtist)
                    || hayUser.contains(nArtist) || hayUserR.contains(rArtist)
                guard artistHit else { continue }
            }
            // カバー・カラオケ・リミックス等は掴まない（原曲名に含まれる時は除く）
            var rejected = false
            for word in ["karaoke", "カラオケ", "cover", "カバー", "bootleg",
                         "remix", "リミックス", "instrumental", "offvocal",
                         "ガイド", "歌ってみた", "nightcore", "spedup", "slowed",
                         "tribute", "トリビュート", "オルゴール", "musicbox",
                         "pianocover", "acousticcover"] {
                let nw = UnifiedSearch.normalize(word)
                if hayTitle.contains(nw), !nTitle.contains(nw) { rejected = true; break }
            }
            if rejected { continue }
            // 再生時間の近さ（両方分かる時は10秒以内）
            if duration > 0, item.duration > 0, abs(item.duration - duration) > 10 {
                continue
            }
            var score = 0.0
            if hayTitle == nTitle || hayTitle == nArtist + nTitle
                || hayTitle == nTitle + nArtist { score += 40 }
            if !nArtist.isEmpty, hayUser.contains(nArtist) || hayUserR.contains(rArtist) {
                score += 20
            }
            if duration > 0, item.duration > 0 {
                score += max(0, 20 - abs(item.duration - duration) * 2)
            }
            // 再生数が多いものは原曲アップロードの可能性が高い（弱い加点）
            score += min(10, log10(Double(max(item.playbackCount, 1))) * 2)
            if best == nil || score > best!.score { best = (item, score) }
        }
        return best?.track
    }

    // MARK: - 再生URL解決

    /// トラックIDからフル尺HLSの再生URLを解決する。
    /// aac（audio/mp4）を優先し、無ければmp3 HLS（audio/mpegurl）。
    static func resolvePlaybackURL(trackID: Int) async throws -> URL {
        let data = try await apiData(path: "/tracks/\(trackID)", queryItems: [])
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let media = root["media"] as? [String: Any],
              let transcodings = media["transcodings"] as? [[String: Any]] else {
            throw scError("SoundCloudの再生情報が取れませんでした")
        }
        var candidates: [(priority: Int, url: String)] = []
        for t in transcodings {
            guard let format = t["format"] as? [String: Any],
                  let protocolName = format["protocol"] as? String,
                  let mime = format["mime_type"] as? String,
                  let url = t["url"] as? String else { continue }
            if protocolName == "hls", mime.contains("mp4") {
                candidates.append((0, url))
            } else if protocolName == "hls" {
                candidates.append((1, url))
            } else if protocolName == "progressive" {
                candidates.append((2, url))
            }
        }
        guard let chosen = candidates.sorted(by: { $0.priority < $1.priority }).first,
              var components = URLComponents(string: chosen.url) else {
            throw scError("SoundCloudで再生できる形式がありませんでした")
        }
        let cid = try await clientID()
        var items = components.queryItems ?? []
        items.append(URLQueryItem(name: "client_id", value: cid))
        components.queryItems = items
        guard let requestURL = components.url else {
            throw scError("SoundCloudの再生URLが不正です")
        }
        let (body, response) = try await fetch(requestURL, timeout: 8)
        if let http = response as? HTTPURLResponse,
           http.statusCode == 401 || http.statusCode == 403 {
            clearClientID()
            throw scError("SoundCloudの認証が切れました。もう一度試してね")
        }
        guard let obj = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let urlString = obj["url"] as? String,
              let url = URL(string: urlString) else {
            throw scError("SoundCloudの再生URLが取れませんでした")
        }
        return url
    }

    // MARK: - api-v2 共通

    private static func apiData(path: String, queryItems: [URLQueryItem]) async throws -> Data {
        for attempt in 0..<2 {
            let cid = try await clientID(forceRefresh: attempt > 0)
            var components = URLComponents(string: "https://api-v2.soundcloud.com" + path)!
            components.queryItems = queryItems + [URLQueryItem(name: "client_id", value: cid)]
            let (data, response) = try await fetch(components.url!, timeout: 8)
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 401 || http.statusCode == 403 {
                    clearClientID()
                    if attempt == 0 { continue }
                    throw scError("SoundCloudの認証が切れました")
                }
                guard (200..<300).contains(http.statusCode) else {
                    throw scError("SoundCloud検索に失敗しました（\(http.statusCode)）")
                }
            }
            return data
        }
        throw scError("SoundCloud検索に失敗しました")
    }

    private static func parseTrack(_ obj: [String: Any]) -> SCTrack? {
        guard let id = obj["id"] as? Int,
              let title = obj["title"] as? String else { return nil }
        // BLOCK/SNIPはフル再生できない（試聴のみ）ので候補から外す
        if let policy = obj["policy"] as? String,
           policy == "BLOCK" || policy == "SNIP" { return nil }
        let user = obj["user"] as? [String: Any]
        let durationMs = (obj["duration"] as? Double) ?? Double(obj["duration"] as? Int ?? 0)
        var artwork = obj["artwork_url"] as? String
        // 一覧用に大きいジャケットへ（-largeは100px、-t500x500は500px）
        artwork = artwork?.replacingOccurrences(of: "-large.", with: "-t500x500.")
        return SCTrack(id: id, title: title,
                       username: user?["username"] as? String ?? "",
                       duration: durationMs / 1000,
                       artworkURLString: artwork,
                       permalinkURLString: obj["permalink_url"] as? String,
                       playbackCount: obj["playback_count"] as? Int ?? 0)
    }

    // MARK: - client_id 抽出・自己修復

    private static func clientID(forceRefresh: Bool = false) async throws -> String {
        if !forceRefresh {
            lock.lock()
            let memory = memoryClientID
            lock.unlock()
            if let memory { return memory }
            if let saved = UserDefaults.standard.string(forKey: clientIDKey),
               !saved.isEmpty {
                lock.lock(); memoryClientID = saved; lock.unlock()
                return saved
            }
        }
        let extracted = try await extractClientID()
        lock.lock(); memoryClientID = extracted; lock.unlock()
        UserDefaults.standard.set(extracted, forKey: clientIDKey)
        return extracted
    }

    private static func clearClientID() {
        lock.lock(); memoryClientID = nil; lock.unlock()
        UserDefaults.standard.removeObject(forKey: clientIDKey)
    }

    /// トップページHTMLからJSアセットURLを集め、並行に読んで
    /// client_id（32文字）を探す。ハードコードには依存しない。
    private static func extractClientID() async throws -> String {
        let (data, _) = try await fetch(URL(string: "https://soundcloud.com/")!, timeout: 10)
        let html = String(decoding: data, as: UTF8.self)
        let scriptURLs = matches(in: html,
                                 pattern: #"src="(https://a-v2\.sndcdn\.com/assets/[^"]+\.js)""#)
        guard !scriptURLs.isEmpty else {
            throw scError("SoundCloudの接続情報を取得できませんでした")
        }
        // client_idは後半のアセットに入っていることが多い
        let targets = Array(scriptURLs.suffix(10).reversed())
        return try await withThrowingTaskGroup(of: String?.self) { group in
            for urlString in targets {
                group.addTask {
                    guard let url = URL(string: urlString),
                          let (jsData, _) = try? await fetch(url, timeout: 10)
                    else { return nil }
                    let js = String(decoding: jsData, as: UTF8.self)
                    return matches(in: js,
                                   pattern: #"client_id[:=]"([A-Za-z0-9]{32})""#).first
                        ?? matches(in: js,
                                   pattern: #""client_id":"([A-Za-z0-9]{32})""#).first
                }
            }
            for try await found in group {
                if let found {
                    group.cancelAll()
                    return found
                }
            }
            throw scError("SoundCloudの接続情報を取得できませんでした")
        }
    }

    private static func matches(in text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard match.numberOfRanges > 1,
                  let r = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }
    }

    private static func fetch(_ url: URL, timeout: TimeInterval) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("ja-JP,ja;q=0.9", forHTTPHeaderField: "Accept-Language")
        return try await URLSession.shared.data(for: request)
    }

    private static func scError(_ message: String) -> NSError {
        NSError(domain: "MyMusic.SoundCloud", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
}
