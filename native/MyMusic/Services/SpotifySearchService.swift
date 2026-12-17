import Foundation

/// Spotify検索（Web Player内部API pathfinder）。
/// 公式Web APIは2026年2月以降Premium所有者の開発者アプリ必須＋検索10件制限で
/// 使えないため、公開embedページのトークン（約25分寿命）で
/// Web Playerそのものの検索ランキングを引く（2026-12-17実測）。
/// 未連携時は匿名トークン。Spotify連携（学習のみ）時はembed取得に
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

    private static let session: URLSession = {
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

    private static func accessToken() async -> String? {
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
    private static func fetchEmbedToken(spDc: String?, spT: String?)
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

    private static func clearToken() {
        lock.lock(); cachedToken = nil; lock.unlock()
    }

    // MARK: - hash自己修復

    private static func currentHash() -> String {
        UserDefaults.standard.string(forKey: hashDefaultsKey) ?? fallbackHash
    }

    private static func saveHash(_ hash: String) {
        UserDefaults.standard.set(hash, forKey: hashDefaultsKey)
    }

    /// open.spotify.com → メインバンドル → xpui-routes-searchチャンクから
    /// searchDesktopのpersisted query hashを収穫する。
    private static func harvestHash() async -> String? {
        guard let home = await fetchText("https://open.spotify.com/"),
              let bundleURL = firstCapture(
                in: home,
                pattern: "(https://open\\.spotifycdn\\.com/cdn/build/web-player/web-player\\.[a-f0-9]+\\.js)")
                ?? firstCapture(in: home, pattern: "(https://[^\"]*web-player\\.[a-f0-9]+\\.js)"),
              let bundle = await fetchText(bundleURL)
        else { return nil }
        if let hash = hashInJS(bundle) { return hash }
        // チャンクIDの対応表は引用符あり/なし両形式があり得る
        let chunkHash = firstCapture(
            in: bundle, pattern: "xpui-routes-search\"?\\s*:\\s*\"?([a-f0-9]{8,})")
            ?? firstCapture(in: bundle,
                            pattern: "xpui-routes-search\\.([a-f0-9]+)\\.js")
        guard let chunkHash,
              let chunk = await fetchText(
                "https://open.spotifycdn.com/cdn/build/web-player/xpui-routes-search.\(chunkHash).js")
        else { return nil }
        return hashInJS(chunk)
    }

    private static func hashInJS(_ js: String) -> String? {
        firstCapture(in: js,
                     pattern: "\"searchDesktop\",\"query\",\"([a-f0-9]{64})\"")
            ?? firstCapture(in: js,
                            pattern: "searchDesktop.{0,60}?([a-f0-9]{64})")
    }

    private static func fetchText(_ urlString: String) async -> String? {
        guard let url = URL(string: urlString),
              let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func firstCapture(in text: String, pattern: String) -> String? {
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
