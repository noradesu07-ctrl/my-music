import Foundation

/// Spotify検索（Web Player内部API pathfinder）。
/// 公式Web APIは2026年2月以降Premium所有者の開発者アプリ必須＋検索10件制限で
/// 使えないため、公開embedページのトークン（約25分寿命）で
/// Web Playerそのものの検索ランキングを引く（2026-12-17実測）。
/// 未連携時は匿名トークン。連携時は本人のプレイリスト取得にも使う（読み取り専用）。Spotify連携時はembed取得に
/// sp_dc cookieを付けて本人のトークンにし、検索をパーソナライズする。
/// 読み取り専用クエリのみで、Spotify側への書き込みは一切しない。
/// 非公式経路なので、失敗したら空を返して呼び出し側がiTunes JP主軸へ
/// フォールバックする。
enum SpotifySearchService {
    struct STrack: Identifiable, Hashable {
        var id: String { uri }
        let uri: String
        let title: String
        let artist: String
        let album: String
        let duration: Double
        let artworkURLString: String?
    }

    /// 旧hashはローテーション後もしばらく通る（実測）。412を受けたら
    /// Web PlayerのJSバンドルから現行hashを収穫して自己修復し、保存する。
    private static let fallbackHash =
        "eef7cc54888d91bdd6802623477873caa3948ae173a0c34fd86827b267e94c03"
    private static let hashDefaultsKey = "spotifySearchDesktopHash"

    /// 認証モードでトークンを取っても匿名に戻った（sp_dc失効）時の通知。
    static let credentialExpiredNotification =
        Notification.Name("spotifyCredentialExpired")

    private static let lock = NSLock()
    private static var cachedToken: (value: String, fetchedAt: Date,
                                     authenticated: Bool)?
    private static var cache: [String: [STrack]] = [:]

    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 6
        // cookieは明示的に付けたものだけを使う（保存・自動送信はしない）
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        return URLSession(configuration: config)
    }()

    /// 連携状態が変わったらトークン・検索キャッシュを破棄する。
    static func invalidateCaches() {
        lock.lock()
        cachedToken = nil
        cache.removeAll()
        lock.unlock()
    }

    /// ログイン直後の検証：このsp_dcで本人のトークンが取れるか。
    static func verifyCredential(spDc: String, spT: String?) async -> Bool {
        guard let fetched = await fetchEmbedToken(spDc: spDc, spT: spT)
        else { return false }
        return !fetched.isAnonymous
    }

    /// 失敗・タイムアウト時は空配列（フォールバックは呼び出し側）。
    /// 全体で約2.5秒を超えたら打ち切って検索表示を止めない。
    static func search(query: String, limit: Int = 30) async -> [STrack] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        // 認証/匿名で並びが変わるのでキャッシュを分ける
        let cacheKey = (SpotifyCredentialStore.load() != nil ? "auth:" : "anon:") + q
        lock.lock(); let hit = cache[cacheKey]; lock.unlock()
        if let hit { return hit }
        let result = await withTaskGroup(of: [STrack]?.self) { group in
            group.addTask { await searchInternal(query: q, limit: limit) }
            group.addTask {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                return nil
            }
            var out: [STrack] = []
            for await value in group {
                if let value { out = value }
                group.cancelAll()
                break
            }
            return out
        }
        if !result.isEmpty {
            lock.lock()
            if cache.count > 60 { cache.removeAll() }
            cache[cacheKey] = result
            lock.unlock()
        }
        return result
    }

    private static func searchInternal(query: String, limit: Int) async -> [STrack] {
        guard let token = await accessToken() else { return [] }
        var (status, tracks) = await requestSearch(query: query, limit: limit,
                                                   token: token, hash: currentHash())
        if status == 401 {
            // トークン失効。再取得して1回だけリトライ
            clearToken()
            guard let fresh = await accessToken() else { return [] }
            (status, tracks) = await requestSearch(query: query, limit: limit,
                                                   token: fresh, hash: currentHash())
        }
        if status == 412 {
            // hashローテーション。バンドルから現行hashを収穫して1回だけリトライ
            if let repaired = await harvestHash() {
                saveHash(repaired)
                guard let token2 = await accessToken() else { return [] }
                (status, tracks) = await requestSearch(query: query, limit: limit,
                                                       token: token2, hash: repaired)
            }
        }
        return status == 200 ? tracks : []
    }

    private static func requestSearch(query: String, limit: Int, token: String,
                                      hash: String) async -> (Int, [STrack]) {
        guard let url = URL(string: "https://api-partner.spotify.com/pathfinder/v2/query")
        else { return (0, []) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("WebPlayer", forHTTPHeaderField: "app-platform")
        request.setValue("ja-JP", forHTTPHeaderField: "Accept-Language")
        request.setValue("application/json;charset=UTF-8",
                         forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "variables": [
                "searchTerm": query, "offset": 0, "limit": limit,
                "numberOfTopResults": 5, "includeAudiobooks": true,
                "includeArtistHasConcertsField": false, "includePreReleases": true,
                "includeLocalConcertsField": false, "includeAuthors": false,
            ],
            "operationName": "searchDesktop",
            "extensions": ["persistedQuery": ["version": 1, "sha256Hash": hash]],
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return (0, []) }
        guard http.statusCode == 200 else { return (http.statusCode, []) }
        return (200, parse(data))
    }

    // MARK: - トークン

    static func accessToken() async -> String? {
        let credential = SpotifyCredentialStore.load()
        lock.lock()
        if let cached = cachedToken,
           cached.authenticated == (credential != nil),
           Date().timeIntervalSince(cached.fetchedAt) < 20 * 60 {
            lock.unlock()
            return cached.value
        }
        lock.unlock()
        guard let fetched = await fetchEmbedToken(spDc: credential?.spDc,
                                                  spT: credential?.spT)
        else { return nil }
        if credential != nil && fetched.isAnonymous {
            // sp_dc失効。匿名検索へ静かにフォールバックし、再ログインを促す
            NotificationCenter.default.post(
                name: credentialExpiredNotification, object: nil)
            lock.lock()
            cachedToken = (fetched.token, Date(), false)
            lock.unlock()
            return fetched.token
        }
        lock.lock()
        cachedToken = (fetched.token, Date(), credential != nil)
        lock.unlock()
        return fetched.token
    }

    /// embedページからトークンを取る。sp_dcを付けると本人のトークンになる。
    static func fetchEmbedToken(spDc: String?, spT: String?)
        async -> (token: String, isAnonymous: Bool)? {
        guard let url = URL(string:
            "https://open.spotify.com/embed/playlist/37i9dQZF1DXcBWIGoYBM5M")
        else { return nil }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        if let spDc {
            var cookie = "sp_dc=\(spDc)"
            if let spT, !spT.isEmpty { cookie += "; sp_t=\(spT)" }
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let html = String(data: data, encoding: .utf8),
              let token = firstCapture(in: html,
                                       pattern: "\"accessToken\":\"([^\"]+)\"")
        else { return nil }
        let isAnonymous = firstCapture(
            in: html, pattern: "\"isAnonymous\":(true|false)") != "false"
        return (token, isAnonymous)
    }

    static func clearToken() {
        lock.lock(); cachedToken = nil; lock.unlock()
    }

    // MARK: - hash自己修復

    private static func currentHash() -> String {
        UserDefaults.standard.string(forKey: hashDefaultsKey) ?? fallbackHash
    }

    private static func saveHash(_ hash: String) {
        UserDefaults.standard.set(hash, forKey: hashDefaultsKey)
    }

    /// open.spotify.com → メインバンドル → 関連チャンクから
    /// 指定operationのpersisted query hashを収穫する。
    static func harvestHash(operation: String = "searchDesktop") async -> String? {
        guard let home = await fetchText("https://open.spotify.com/"),
              let bundleURL = firstCapture(
                in: home,
                pattern: "(https://open\\.spotifycdn\\.com/cdn/build/web-player/web-player\\.[a-f0-9]+\\.js)")
                ?? firstCapture(in: home, pattern: "(https://[^\"]*web-player\\.[a-f0-9]+\\.js)"),
              let bundle = await fetchText(bundleURL)
        else { return nil }
        if let hash = hashInJS(bundle, operation: operation) { return hash }
        // チャンクIDの対応表は引用符あり/なし両形式があり得る。
        // operation名から当たりそうなチャンクを優先して数個だけ見る
        let hints: [String]
        switch operation {
        case "searchDesktop": hints = ["xpui-routes-search"]
        case "libraryV3": hints = ["xpui-routes-your-library", "xpui-routes-collection",
                                   "xpui-routes-home"]
        default: hints = ["xpui-routes-playlist", "xpui-routes-collection",
                          "xpui-routes-your-library"]
        }
        var chunkNames = hints
        if let regex = try? NSRegularExpression(
            pattern: "(xpui-[a-z0-9-]*?(?:playlist|library|collection|search)[a-z0-9-]*)") {
            for match in regex.matches(in: bundle,
                                       range: NSRange(bundle.startIndex..., in: bundle)) {
                if let range = Range(match.range(at: 1), in: bundle) {
                    let name = String(bundle[range])
                    if !chunkNames.contains(name) { chunkNames.append(name) }
                }
            }
        }
        for name in chunkNames.prefix(8) {
            let chunkHash = firstCapture(
                in: bundle, pattern: "\(name)\"?\\s*:\\s*\"?([a-f0-9]{8,})")
                ?? firstCapture(in: bundle, pattern: "\(name)\\.([a-f0-9]+)\\.js")
            guard let chunkHash,
                  let chunk = await fetchText(
                    "https://open.spotifycdn.com/cdn/build/web-player/\(name).\(chunkHash).js")
            else { continue }
            if let hash = hashInJS(chunk, operation: operation) { return hash }
        }
        return nil
    }

    private static func hashInJS(_ js: String, operation: String) -> String? {
        firstCapture(in: js,
                     pattern: "\"\(operation)\",\"query\",\"([a-f0-9]{64})\"")
            ?? firstCapture(in: js,
                            pattern: "\(operation).{0,60}?([a-f0-9]{64})")
    }

    static func fetchText(_ urlString: String) async -> String? {
        guard let url = URL(string: urlString),
              let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func firstCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }

    // MARK: - パース

    private struct SearchResponse: Decodable {
        struct Payload: Decodable { let searchV2: SearchV2? }
        struct SearchV2: Decodable { let tracksV2: TracksPage? }
        struct TracksPage: Decodable { let items: [Item]? }
        struct Item: Decodable { let item: Wrapper? }
        struct Wrapper: Decodable { let data: TrackData? }
        struct TrackData: Decodable {
            let name: String?
            let uri: String?
            let duration: Duration?
            let artists: Artists?
            let albumOfTrack: Album?
        }
        struct Duration: Decodable { let totalMilliseconds: Int? }
        struct Artists: Decodable { let items: [ArtistItem]? }
        struct ArtistItem: Decodable { let profile: Profile? }
        struct Profile: Decodable { let name: String? }
        struct Album: Decodable {
            let name: String?
            let coverArt: CoverArt?
        }
        struct CoverArt: Decodable { let sources: [Source]? }
        struct Source: Decodable {
            let url: String?
            let width: Int?
            let height: Int?
        }
        let data: Payload?
    }

    private static func parse(_ data: Data) -> [STrack] {
        guard let decoded = try? JSONDecoder().decode(SearchResponse.self, from: data),
              let items = decoded.data?.searchV2?.tracksV2?.items
        else { return [] }
        return items.compactMap { item in
            guard let track = item.item?.data,
                  let name = track.name, !name.isEmpty,
                  let uri = track.uri else { return nil }
            let artist = (track.artists?.items ?? [])
                .compactMap { $0.profile?.name }
                .joined(separator: ", ")
            let sources = track.albumOfTrack?.coverArt?.sources ?? []
            // 300px以上で一番小さいもの、無ければ最大のもの
            let artwork = sources
                .filter { ($0.width ?? 0) >= 300 }
                .min { ($0.width ?? 0) < ($1.width ?? 0) }?.url
                ?? sources.max { ($0.width ?? 0) < ($1.width ?? 0) }?.url
            return STrack(uri: uri, title: name, artist: artist,
                          album: track.albumOfTrack?.name ?? "",
                          duration: Double(track.duration?.totalMilliseconds ?? 0) / 1000.0,
                          artworkURLString: artwork)
        }
    }
}

// MARK: - 自分のプレイリスト取得（連携済みのみ・読み取り専用）

extension SpotifySearchService {
    struct SPlaylist: Identifiable, Hashable {
        var id: String { uri }
        let uri: String
        let name: String
        let ownerName: String
        let artworkURLString: String?
        var trackCount: Int? = nil
    }

    enum PlaylistError: Error {
        case notLinked      // 未連携
        case needsRelogin   // sp_dc失効（匿名に戻った）
        case failed(String)
        var message: String {
            switch self {
            case .notLinked: return "Spotifyに連携すると、自分のプレイリストを取り込めるよ"
            case .needsRelogin: return "連携が切れてるみたい。再ログインしてね"
            case .failed(let detail): return "プレイリストを取得できなかった（\(detail)）"
            }
        }
    }

    // 2026-10時点のWeb Playerキャプチャ由来のfallback hash。
    // ローテーションで412になったらバンドルから収穫して自己修復する。
    private static let libraryV3FallbackHash =
        "390c78e5b951029bad359785e69b07b536a509c581cbcd0aded5e5067f187455"
    private static let fetchPlaylistFallbackHash =
        "21ea11a6ac75a5f3e01fd365d29c18e0a4a8b7dc09f89bbb5d73910190c6acaf"

    /// 自分のライブラリにあるプレイリスト一覧（libraryV3、フォルダ内も展開）。
    /// お気に入り（Liked Songs）は疑似URIで中身を引けないため含めない。
    static func fetchMyPlaylists() async -> Result<[SPlaylist], PlaylistError> {
        var playlists: [SPlaylist] = []
        var offset = 0
        while true {
            let variables: [String: Any] = [
                "order": NSNull(), "textFilter": "",
                "features": ["LIKED_SONGS", "YOUR_EPISODES_V2", "PRERELEASES",
                             "PRERELEASES_V2", "CLIPS", "EVENTS"],
                "limit": 50, "offset": offset,
                "flatten": true, "expandedFolders": [],
                "folderUri": NSNull(), "includeFoldersWhenFlattening": false,
            ]
            switch await pathfinder(operation: "libraryV3", variables: variables,
                                    fallbackHash: libraryV3FallbackHash) {
            case .failure(let error): return .failure(error)
            case .success(let json):
                let page = dict(dict(dict(json["data"])?["me"])?["libraryV3"])
                let total = page?["totalCount"] as? Int ?? 0
                let items = page?["items"] as? [[String: Any]] ?? []
                for entry in items {
                    guard let wrapper = dict(entry["item"]),
                          wrapper["__typename"] as? String == "PlaylistResponseWrapper",
                          let data = dict(wrapper["data"]),
                          let uri = data["uri"] as? String,
                          uri.hasPrefix("spotify:playlist:"),
                          let name = data["name"] as? String else { continue }
                    let owner = dict(dict(data["ownerV2"])?["data"])?["name"] as? String ?? ""
                    playlists.append(SPlaylist(
                        uri: uri, name: name, ownerName: owner,
                        artworkURLString: playlistArtwork(data)))
                }
                offset += items.count
                if items.isEmpty || offset >= total || offset >= 500 {
                    return .success(playlists)
                }
            }
        }
    }

    /// プレイリストの曲数（fetchPlaylistを1件だけ引いてtotalCountを見る）
    static func playlistTrackCount(uri: String) async -> Int? {
        let variables: [String: Any] = [
            "uri": uri, "offset": 0, "limit": 1,
            "enableWatchFeedEntrypoint": true,
            "includeEpisodeContentRatingsV2": true,
        ]
        guard case .success(let json) = await pathfinder(
            operation: "fetchPlaylist", variables: variables,
            fallbackHash: fetchPlaylistFallbackHash) else { return nil }
        return playlistContent(json)?["totalCount"] as? Int
    }

    /// プレイリスト内の全曲（fetchPlaylist→fetchPlaylistContentsでページング）。
    /// エピソード等の曲でない項目は除く。
    static func fetchPlaylistTracks(uri: String)
        async -> Result<[STrack], PlaylistError> {
        var tracks: [STrack] = []
        var offset = 0
        var total = Int.max
        while offset < total {
            let first = offset == 0
            var variables: [String: Any] = [
                "uri": uri, "offset": offset, "limit": 100,
                "includeEpisodeContentRatingsV2": true,
            ]
            if first { variables["enableWatchFeedEntrypoint"] = true }
            switch await pathfinder(
                operation: first ? "fetchPlaylist" : "fetchPlaylistContents",
                variables: variables, fallbackHash: fetchPlaylistFallbackHash) {
            case .failure(let error): return .failure(error)
            case .success(let json):
                guard let content = playlistContent(json) else {
                    return .failure(.failed("応答の形が想定と違う"))
                }
                total = content["totalCount"] as? Int ?? 0
                let items = content["items"] as? [[String: Any]] ?? []
                if items.isEmpty { return .success(tracks) }
                for entry in items {
                    guard let data = dict(dict(entry["itemV2"])?["data"]),
                          let name = data["name"] as? String, !name.isEmpty,
                          let trackURI = data["uri"] as? String,
                          trackURI.hasPrefix("spotify:track:") else { continue }
                    let artists = (dict(data["artists"])?["items"] as? [[String: Any]] ?? [])
                        .compactMap { dict($0["profile"])?["name"] as? String }
                    let album = dict(data["albumOfTrack"])
                    let sources = dict(album?["coverArt"])?["sources"] as? [[String: Any]] ?? []
                    let artwork = sources
                        .filter { ($0["width"] as? Int ?? 0) >= 300 }
                        .min { ($0["width"] as? Int ?? 0) < ($1["width"] as? Int ?? 0) }?["url"] as? String
                        ?? sources.max { ($0["width"] as? Int ?? 0) < ($1["width"] as? Int ?? 0) }?["url"] as? String
                    let ms = dict(data["trackDuration"])?["totalMilliseconds"] as? Int ?? 0
                    tracks.append(STrack(
                        uri: trackURI, title: name,
                        artist: artists.joined(separator: ", "),
                        album: album?["name"] as? String ?? "",
                        duration: Double(ms) / 1000.0,
                        artworkURLString: artwork))
                }
                offset += items.count
            }
        }
        return .success(tracks)
    }

    // MARK: - pathfinder共通（本人のトークン必須）

    private static func pathfinder(operation: String, variables: [String: Any],
                                   fallbackHash: String)
        async -> Result<[String: Any], PlaylistError> {
        guard SpotifyCredentialStore.load() != nil else { return .failure(.notLinked) }
        let key = "spotifyHash-\(operation)"
        var hash = UserDefaults.standard.string(forKey: key) ?? fallbackHash
        for attempt in 0..<3 {
            guard let token = await authenticatedToken() else {
                return .failure(.needsRelogin)
            }
            let (status, json) = await requestPathfinder(
                operation: operation, variables: variables, token: token, hash: hash)
            switch status {
            case 200:
                if let json { return .success(json) }
                return .failure(.failed("応答を読めなかった"))
            case 401 where attempt == 0:
                clearToken()   // トークン失効。再取得してリトライ
            case 412 where attempt < 2:
                // hashローテーション。収穫して保存し、リトライ
                guard let repaired = await harvestHash(operation: operation)
                else { return .failure(.failed("Spotify側の仕様変更で取得できない")) }
                hash = repaired
                UserDefaults.standard.set(repaired, forKey: key)
            default:
                return .failure(.failed("HTTP \(status)"))
            }
        }
        return .failure(.failed("リトライ上限"))
    }

    /// 本人のトークンだけを返す。匿名に戻ったら（sp_dc失効）nil。
    private static func authenticatedToken() async -> String? {
        guard let credential = SpotifyCredentialStore.load() else { return nil }
        guard let fetched = await fetchEmbedToken(spDc: credential.spDc,
                                                  spT: credential.spT)
        else { return nil }
        if fetched.isAnonymous {
            NotificationCenter.default.post(
                name: credentialExpiredNotification, object: nil)
            return nil
        }
        return fetched.token
    }

    private static func requestPathfinder(operation: String,
                                          variables: [String: Any],
                                          token: String, hash: String)
        async -> (Int, [String: Any]?) {
        guard let url = URL(string: "https://api-partner.spotify.com/pathfinder/v2/query")
        else { return (0, nil) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("WebPlayer", forHTTPHeaderField: "app-platform")
        request.setValue("ja-JP", forHTTPHeaderField: "Accept-Language")
        request.setValue("application/json;charset=UTF-8",
                         forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "variables": variables,
            "operationName": operation,
            "extensions": ["persistedQuery": ["version": 1, "sha256Hash": hash]],
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        // 検索用sessionは4秒で打ち切るので、プレイリスト取得は長めのsessionで
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        let longSession = URLSession(configuration: config)
        guard let (data, response) = try? await longSession.data(for: request),
              let http = response as? HTTPURLResponse else { return (0, nil) }
        guard http.statusCode == 200 else { return (http.statusCode, nil) }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return (200, json)
    }

    private static func playlistContent(_ json: [String: Any]) -> [String: Any]? {
        dict(dict(dict(json["data"])?["playlistV2"])?["content"])
    }

    private static func playlistArtwork(_ data: [String: Any]) -> String? {
        let items = dict(data["images"])?["items"] as? [[String: Any]] ?? []
        let sources = items.first?["sources"] as? [[String: Any]] ?? []
        return sources
            .filter { ($0["width"] as? Int ?? 0) >= 300 }
            .min { ($0["width"] as? Int ?? 0) < ($1["width"] as? Int ?? 0) }?["url"] as? String
            ?? (sources.first?["url"] as? String)
    }

    private static func dict(_ value: Any?) -> [String: Any]? {
        value as? [String: Any]
    }
}
