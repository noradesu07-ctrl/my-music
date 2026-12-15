import Foundation
import CryptoKit
import Security
import SwiftUI
import WebKit

/// Qobuzロスレス（FLAC）をフォールバック音源として使うサービス。
/// 認証は初回だけブラウザ確認（captcha）が必要で、セッションはKeychainに保存する。
/// 失敗・未認証・不一致の場合は呼び出し側がYouTube Musicに落ちる前提。
@MainActor
final class QobuzService: ObservableObject {
    static let shared = QobuzService()

    struct QTrack: Identifiable, Hashable, Sendable {
        var id: String
        var title: String
        var artist: String
        var album: String
        var duration: Double
        var artworkURL: URL?
        var popularity: Double = 0
        var track: Track {
            var t = Track(title: title, artist: artist, album: album, duration: duration)
            t.qobuzTrackID = id
            t.artworkURLString = artworkURL?.absoluteString
            t.sourceURL = "https://open.qobuz.com/track/\(id)"
            return t
        }
    }

    struct StreamInfo: Sendable {
        var url: URL
        var label: String
    }

    enum QError: LocalizedError {
        case notVerified, notFound, http(Int, String), rateLimited(Date)
        var errorDescription: String? {
            switch self {
            case .notVerified: return "Qobuzの認証が必要です"
            case .notFound: return "Qobuzで見つかりませんでした"
            case .http(let code, let msg): return "Qobuzエラー HTTP \(code) \(msg)"
            case .rateLimited(let until):
                let mins = max(1, Int(ceil(until.timeIntervalSinceNow / 60)))
                return "Qobuzが混み合って制限中です（あと約\(mins)分）。YouTube Musicで保存するか、少し待ってね"
            }
        }
        var isRateLimited: Bool {
            if case .rateLimited = self { return true }
            return false
        }
    }

    @Published var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: "qobuzEnabled") }
    }
    @Published private(set) var verified = false
    @Published private(set) var expiresAt: Date? = nil
    @Published var statusText = ""
    @Published private(set) var lastError = ""
    /// 429クールダウン期限（永続化）。期限内はブローカーの
    /// ダウンロード枠を一切叩かない（繰り返すと制限が延びるため）
    @Published private(set) var cooldownUntil: Date? = nil
    var inCooldown: Bool { cooldownUntil.map { Date() < $0 } ?? false }

    var isActive: Bool { enabled && verified }

    private struct Record: Codable {
        var installID: String
        var sessionID: String = ""
        var sessionSecret: String = ""
        var expiresAt: String = ""
    }

    private var record: Record
    private var matchCache: [String: String] = [:]   // 正規化キー -> qobuz track id
    private var streamCache: [String: (StreamInfo, Date)] = [:]
    private var prefetching: Set<String> = []
    private var streamTasks: [String: Task<StreamInfo, Error>] = [:]
    private var resolveTasks: [String: Task<StreamInfo?, Never>] = [:]

    private static let base = "https://api.zarz.moe/v2"
    private static let appVersion = "qobuz-web@1.2.21"
    private static let userAgent = "Mornye/5.4.0"
    private static let callback = "mornye://session-grant"

    private init() {
        enabled = UserDefaults.standard.object(forKey: "qobuzEnabled") as? Bool ?? true
        if let data = Self.keychainRead(),
           let saved = try? JSONDecoder().decode(Record.self, from: data) {
            record = saved
        } else {
            record = Record(installID: Self.randomHex(16))
        }
        matchCache = UserDefaults.standard.dictionary(forKey: "qobuzMatchCache")
            as? [String: String] ?? [:]
        let savedCooldown = UserDefaults.standard.double(forKey: "qobuzCooldownUntil")
        if savedCooldown > Date().timeIntervalSince1970 {
            cooldownUntil = Date(timeIntervalSince1970: savedCooldown)
        }
        refreshState()
    }

    private func refreshState() {
        expiresAt = Self.parseDate(record.expiresAt)
        verified = !record.sessionID.isEmpty && !record.sessionSecret.isEmpty
            && (expiresAt.map { Date() < $0 } ?? true)
        if !verified, !record.sessionID.isEmpty {
            record.sessionID = ""; record.sessionSecret = ""; record.expiresAt = ""
            save()
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(record) {
            Self.keychainWrite(data)
        }
        expiresAt = Self.parseDate(record.expiresAt)
        verified = !record.sessionID.isEmpty && !record.sessionSecret.isEmpty
            && (expiresAt.map { Date() < $0 } ?? true)
    }

    func forget() {
        record.sessionID = ""; record.sessionSecret = ""; record.expiresAt = ""
        matchCache = [:]; streamCache = [:]
        save()
        statusText = "認証を解除しました"
    }

    // MARK: - 認証

    /// captchaページのURL。空文字なら認証なしでセッションが発行された。
    func verificationURL() async throws -> String {
        let url = "\(Self.base)/bootstrap?app_version=\(Self.appVersion.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? Self.appVersion)&install_id=\(record.installID)"
        let (data, code) = try await Self.http(method: "GET", url: url, body: nil, headers: [:])
        guard (200...299).contains(code) else { throw QError.http(code, "bootstrap") }
        let body = Self.jsonObject(data)
        if let sid = body["session_id"] as? String, !sid.isEmpty,
           let secret = body["session_secret"] as? String, !secret.isEmpty {
            record.sessionID = sid; record.sessionSecret = secret
            record.expiresAt = body["expires_at"] as? String ?? ""
            save()
            return ""
        }
        if let auth = body["auth_url"] as? String, !auth.isEmpty { return auth }
        if let challenge = body["challenge_url"] as? String, !challenge.isEmpty { return challenge }
        if let cid = body["challenge_id"] as? String, !cid.isEmpty {
            let cb = "\(Self.callback)?cb_version=v2grant"
            let enc = { (s: String) in s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s }
            return "\(Self.base)/challenge?id=\(enc(cid))&cb=\(enc(cb))"
        }
        throw QError.http(code, "challengeが返りませんでした")
    }

    func completeGrant(_ grant: String) async throws {
        let payload: [String: Any] = [
            "grant": grant, "install_id": record.installID,
            "app_version": Self.appVersion, "platform": "extension",
        ]
        let body = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let (data, code) = try await Self.http(
            method: "POST", url: "\(Self.base)/session/exchange", body: body,
            headers: ["Content-Type": "application/json"])
        guard (200...299).contains(code) else { throw QError.http(code, "exchange") }
        let fields = Self.jsonObject(data)
        guard let sid = fields["session_id"] as? String, !sid.isEmpty,
              let secret = fields["session_secret"] as? String, !secret.isEmpty else {
            throw QError.http(code, "セッションが返りませんでした")
        }
        record.sessionID = sid; record.sessionSecret = secret
        record.expiresAt = fields["expires_at"] as? String ?? ""
        save()
        statusText = "認証できました"
    }

    static func grant(from string: String) -> String? {
        if string.hasPrefix("gr_") { return string }
        guard string.hasPrefix(callback),
              let comps = URLComponents(string: string),
              let grant = comps.queryItems?.first(where: { $0.name == "grant" })?.value,
              !grant.isEmpty else { return nil }
        return grant
    }

    // MARK: - 署名付きリクエスト

    private func signedHeaders(method: String, path: String, body: Data?) -> [String: String] {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        let timestamp = formatter.string(from: Date(timeIntervalSince1970: Double(nowMs) / 1000))
        let bodyText = body.map { String(decoding: $0, as: UTF8.self) } ?? ""
        let hash = Self.sha256Hex(bodyText)
        let window = (nowMs / 1000) / 300
        let rolling = Self.hmacBase64URL(key: record.sessionSecret,
                                         message: "\(window):\(record.sessionID)")
        let nonce = Self.randomHex(12)
        let signing = ["ZARZ-HMAC-V1", method, path, "", hash, timestamp, nonce,
                       record.sessionID, Self.appVersion, "extension"].joined(separator: "\n")
        let signature = Self.hmacBase64URL(key: rolling, message: signing)
        return [
            "X-Zarz-Session": record.sessionID,
            "X-Zarz-Timestamp": timestamp,
            "X-Zarz-Nonce": nonce,
            "X-Zarz-Body-SHA256": hash,
            "X-Zarz-Signature": signature,
            "X-Zarz-App-Version": Self.appVersion,
            "X-Zarz-Platform": "extension",
        ]
    }

    private func signedRequest(method: String, path: String,
                               payload: [String: Any]? = nil,
                               extraHeaders: [String: String] = [:]) async throws -> [String: Any] {
        guard verified else { throw QError.notVerified }
        await refreshIfDue()
        let body = payload.map {
            (try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys])) ?? Data()
        }
        let signPath = "/v2" + String(path.split(separator: "?").first ?? "")
        var headers = signedHeaders(method: method, path: signPath, body: body)
        if body != nil { headers["Content-Type"] = "application/json" }
        for (k, v) in extraHeaders { headers[k] = v }
        let (data, code) = try await Self.http(method: method, url: Self.base + path,
                                               body: body, headers: headers)
        let object = Self.jsonObject(data)
        if (200...299).contains(code) { return object }
        if code == 429 {
            // 即止め：画質を落としての再試行等は制限を悪化させるだけ
            let retry = (object["retry_after"] as? NSNumber)?.doubleValue
                ?? (object["retryAfter"] as? NSNumber)?.doubleValue
            let until = Date().addingTimeInterval(min(max(retry ?? 600, 60), 86400))
            cooldownUntil = until
            UserDefaults.standard.set(until.timeIntervalSince1970,
                                      forKey: "qobuzCooldownUntil")
            statusText = QError.rateLimited(until).localizedDescription
            throw QError.rateLimited(until)
        }
        let errorCode = (object["code"] as? String ?? "").uppercased()
        if (code == 401 && errorCode == "SESSION_INVALID")
            || (code == 428 && errorCode == "VERIFY_REQUIRED") {
            record.sessionID = ""; record.sessionSecret = ""; record.expiresAt = ""
            save()
            statusText = "認証が切れました。もう一度認証してね"
            throw QError.notVerified
        }
        throw QError.http(code, "\(path) \(object["code"] as? String ?? "") \(object["error"] as? String ?? "") \(object["origin"] as? String ?? "")")
    }

    private func refreshIfDue() async {
        guard let expiry = expiresAt, verified,
              expiry.timeIntervalSinceNow < 3600, expiry.timeIntervalSinceNow > 0 else { return }
        let payload: [String: Any] = ["install_id": record.installID]
        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        else { return }
        var headers = signedHeaders(method: "POST", path: "/v2/session/refresh", body: body)
        headers["Content-Type"] = "application/json"
        guard let (data, code) = try? await Self.http(
            method: "POST", url: "\(Self.base)/session/refresh", body: body, headers: headers),
              (200...299).contains(code) else { return }
        let fields = Self.jsonObject(data)
        if let sid = fields["session_id"] as? String, !sid.isEmpty { record.sessionID = sid }
        if let secret = fields["session_secret"] as? String, !secret.isEmpty {
            record.sessionSecret = secret
        }
        if let exp = fields["expires_at"] as? String, !exp.isEmpty { record.expiresAt = exp }
        save()
    }

    // MARK: - 検索・マッチ・ストリーム

    func search(query: String, limit: Int = 10) async throws -> [QTrack] {
        // 日本語クエリはローマ字版でも引く（Qobuzは邦楽がローマ字表記中心）
        var queries = [query]
        let romaji = Self.romaji(query)
        if romaji != Self.normalize(query), romaji.count >= 2 { queries.append(romaji) }
        var merged: [String: QTrack] = [:]
        var order: [String] = []
        var firstError: Error? = nil
        // 日本語版とローマ字版を並行検索（直列だと2往復分待つ）
        let all: [[QTrack]] = await withTaskGroup(of: [QTrack].self) { group in
            for q in queries {
                group.addTask { @MainActor in
                    (try? await self.searchOnce(query: q, limit: max(limit, 20))) ?? []
                }
            }
            var out: [[QTrack]] = []
            for await r in group { out.append(r) }
            return out
        }
        for tracks in all {
            for track in tracks {
                if merged[track.id] == nil { order.append(track.id) }
                merged[track.id] = track
            }
        }
        if merged.isEmpty, queries.count > 0 {
            // 並行検索が全滅したら1回だけ素で試してエラーを拾う
            do { _ = try await searchOnce(query: queries[0], limit: limit) }
            catch { firstError = error }
        }
        if merged.isEmpty, let firstError { throw firstError }
        return order.compactMap { merged[$0] }
    }

    nonisolated private static let romajiCache = NSCache<NSString, NSString>()
    nonisolated static func romaji(_ string: String) -> String {
        if let hit = romajiCache.object(forKey: string as NSString) { return hit as String }
        let mutable = NSMutableString(string: string)
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        let out = normalize(mutable as String)
        romajiCache.setObject(out as NSString, forKey: string as NSString)
        return out
    }

    private func searchOnce(query: String, limit: Int) async throws -> [QTrack] {

        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        let object: [String: Any]
        do {
            object = try await signedRequest(
                method: "GET",
                path: "/qbz/track/search?query=\(q)&limit=\(limit)&offset=0&app_id=798273057")
        } catch QError.notVerified {
            throw QError.notVerified
        } catch {
            // 公開APIフォールバック（返らないことが多い）
            let (data, _) = try await Self.http(
                method: "GET",
                url: "https://www.qobuz.com/api.json/0.2/track/search?query=\(q)&limit=\(limit)&offset=0",
                body: nil, headers: ["X-App-Id": "735532640"])
            object = Self.jsonObject(data)
        }
        let items = ((object["tracks"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
        return items.compactMap { item in
            if let streamable = item["streamable"] as? Bool, !streamable { return nil }
            guard let id = Self.idString(item["id"]) else { return nil }
            let album = item["album"] as? [String: Any]
            var title = item["title"] as? String ?? ""
            if let version = item["version"] as? String, !version.isEmpty {
                title += " (\(version))"
            }
            let artist = (item["performer"] as? [String: Any])?["name"] as? String
                ?? (album?["artist"] as? [String: Any])?["name"] as? String ?? ""
            let image = (album?["image"] as? [String: Any])?["large"] as? String
            return QTrack(
                id: id, title: title, artist: artist,
                album: album?["title"] as? String ?? "",
                duration: (item["duration"] as? NSNumber)?.doubleValue ?? 0,
                artworkURL: image.flatMap(URL.init(string:)),
                popularity: (item["popularity"] as? NSNumber)?.doubleValue ?? 0)
        }
    }

    /// タイトル＋アーティスト＋尺で一番近い曲を選ぶ。自信がなければnil（誤マッチ防止）。
    func match(title: String, artist: String, album: String, duration: Double) async -> QTrack? {
        let key = Self.normalize(title) + "|" + Self.normalize(artist)
        let results = (try? await search(query: "\(title) \(artist)", limit: 10)) ?? []
        var best: (QTrack, Double)? = nil
        for candidate in results {
            let score = Self.score(candidate, title: title, artist: artist,
                                   album: album, duration: duration)
            if best == nil || score > best!.1 { best = (candidate, score) }
        }
        guard let best, best.1 >= 60 else { return nil }
        matchCache[key] = best.0.id
        UserDefaults.standard.set(matchCache, forKey: "qobuzMatchCache")
        return best.0
    }

    func stream(trackID: String) async throws -> StreamInfo {
        if let cached = streamCache[trackID], cached.1 > Date() {
            return cached.0
        }
        if inCooldown, let cooldownUntil { throw QError.rateLimited(cooldownUntil) }
        // 先読みとタップが重なっても解決は1回だけ（合流）
        if let task = streamTasks[trackID] { return try await task.value }
        let task: Task<StreamInfo, Error> = Task { @MainActor in
            try await self.fetchStream(trackID: trackID)
        }
        streamTasks[trackID] = task
        do {
            let info = try await task.value
            streamTasks[trackID] = nil
            return info
        } catch {
            streamTasks[trackID] = nil
            throw error
        }
    }

    private func fetchStream(trackID: String) async throws -> StreamInfo {
        let trackURL = "https://open.qobuz.com/track/\(trackID)"
        let ticketObject = try await signedRequest(method: "POST", path: "/tickets", payload: [
            "capability": "download_ticket",
            "provider": "qbz",
            "resource_hash": Self.sha256Hex("qbz:track:\(trackURL.lowercased())"),
        ])
        guard let ticket = (ticketObject["ticket_id"] as? String)
                ?? (ticketObject["ticket"] as? String), !ticket.isEmpty else {
            throw QError.http(0, "チケットが返りませんでした")
        }
        var payload: [String: Any] = [:]
        var lastFailure: Error = QError.notFound
        for (index, quality) in ["hi-res-max", "hi-res", "lossless", "cd"].enumerated() {
            do {
                let useTicket = index == 0 ? ticket : try await freshTicket(trackURL: trackURL)
                payload = try await signedRequest(method: "POST", path: "/dl/qbz", payload: [
                    "quality": quality,
                    "upload_to_r2": false,
                    "id": trackID,
                    "type": "track",
                    "url": trackURL,
                ], extraHeaders: ["X-Zarz-Ticket": useTicket])
                break
            } catch {
                lastFailure = error
                if let qe = error as? QError, qe.isRateLimited { throw error }
                if index == 3 { throw error }
            }
        }
        _ = lastFailure
        let nested = payload["data"] as? [String: Any]
        var urlString: String? = nil
        for object in [payload, nested].compactMap({ $0 }) {
            for key in ["download_url", "url", "link"] {
                if let value = object[key] as? String, !value.isEmpty {
                    urlString = value; break
                }
            }
            if urlString != nil { break }
        }
        guard let urlString, let url = URL(string: urlString) else { throw QError.notFound }
        let bitDepth = ((payload["bit_depth"] ?? nested?["bit_depth"]) as? NSNumber)?.intValue
        var rate = ((payload["sampling_rate"] ?? nested?["sampling_rate"]) as? NSNumber)?.doubleValue
        if let r = rate, r < 1000 { rate = r * 1000 }
        var label = "FLAC ロスレス"
        if let bitDepth, let rate {
            let khz = rate / 1000
            label += " \(bitDepth)bit/\(khz.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(khz)) : String(khz))kHz"
        }
        let info = StreamInfo(url: url, label: label)
        streamCache[trackID] = (info, Date().addingTimeInterval(3600))
        return info
    }

    private func freshTicket(trackURL: String) async throws -> String {
        let object = try await signedRequest(method: "POST", path: "/tickets", payload: [
            "capability": "download_ticket", "provider": "qbz",
            "resource_hash": Self.sha256Hex("qbz:track:\(trackURL.lowercased())"),
        ])
        guard let ticket = (object["ticket_id"] as? String) ?? (object["ticket"] as? String),
              !ticket.isEmpty else { throw QError.http(0, "チケットが返りませんでした") }
        return ticket
    }

    /// 再生用：マッチ→ストリームをまとめて。失敗はnil（YTMへフォールバック）。
    func resolveForPlayback(title: String, artist: String, album: String,
                            duration: Double, qobuzID: String? = nil) async -> StreamInfo? {
        guard isActive, !inCooldown else { return nil }
        let joinKey = qobuzID ?? (Self.normalize(title) + "|" + Self.normalize(artist))
        if let task = resolveTasks[joinKey] { return await task.value }
        let task: Task<StreamInfo?, Never> = Task { @MainActor in
            await self.resolveUnjoined(title: title, artist: artist, album: album,
                                       duration: duration, qobuzID: qobuzID)
        }
        resolveTasks[joinKey] = task
        let result = await task.value
        resolveTasks[joinKey] = nil
        return result
    }

    private func resolveUnjoined(title: String, artist: String, album: String,
                                 duration: Double, qobuzID: String?) async -> StreamInfo? {
        do {
            if let qobuzID {
                return try await stream(trackID: qobuzID)
            }
            let key = Self.normalize(title) + "|" + Self.normalize(artist)
            if let cachedID = matchCache[key] {
                return try await stream(trackID: cachedID)
            }
            guard let matched = await match(title: title, artist: artist,
                                            album: album, duration: duration) else {
                return nil
            }
            return try await stream(trackID: matched.id)
        } catch {
            lastError = error.localizedDescription
            statusText = "Qobuz失敗：\(lastError)"
            return nil
        }
    }

    /// 検索上位・次曲のQobuz解決を先読み（タップ時にキャッシュ済みにする）
    func prefetch(title: String, artist: String, album: String,
                  duration: Double, qobuzID: String? = nil) {
        guard isActive, !inCooldown else { return }
        let key = qobuzID ?? (Self.normalize(title) + "|" + Self.normalize(artist))
        guard !prefetching.contains(key) else { return }
        prefetching.insert(key)
        Task { @MainActor in
            if let info = await self.resolveForPlayback(
                title: title, artist: artist, album: album,
                duration: duration, qobuzID: qobuzID) {
                // 先頭64KBを温めてCDN初回バイトをタップ前に済ませる
                var req = URLRequest(url: info.url)
                req.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
                req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
                req.timeoutInterval = 8
                _ = try? await URLSession.shared.data(for: req)
            }
            self.prefetching.remove(key)
        }
    }

    /// FLACを一時ファイルへダウンロード（取り込み用）。
    func downloadFLAC(trackID: String,
                      progress: @escaping @Sendable (Double) -> Void) async throws -> (url: URL, label: String) {
        let info = try await stream(trackID: trackID)
        var request = URLRequest(url: info.url)
        request.setValue("bytes=0-", forHTTPHeaderField: "Range")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let (tempURL, response) = try await URLSession.shared.download(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw QError.http(http.statusCode, "FLACダウンロード")
        }
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("qobuz-\(trackID).flac")
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tempURL, to: dest)
        progress(1)
        return (dest, info.label)
    }

    // MARK: - スコアリング

    private static func score(_ candidate: QTrack, title: String, artist: String,
                              album: String, duration: Double) -> Double {
        var score = 0.0
        let ct = normalize(candidate.title), t = normalize(title)
        let ca = normalize(candidate.artist), a = normalize(artist)
        if ct == t { score += 50 }
        else if ct.contains(t) || t.contains(ct) { score += 35 }
        else { return 0 }
        if !a.isEmpty {
            if ca == a { score += 30 }
            else if ca.contains(a) || a.contains(ca) { score += 20 }
        }
        if duration > 0, candidate.duration > 0 {
            let diff = abs(candidate.duration - duration)
            if diff <= 2 { score += 20 }
            else if diff <= 5 { score += 10 }
            else if diff > 15 { score -= 40 }
        }
        if !album.isEmpty, normalize(candidate.album) == normalize(album) { score += 5 }
        // ライブ/カラオケ等の混入を避ける（元のタイトルにある場合は除く）
        for word in ["live", "karaoke", "instrumental", "cover", "ライブ", "カラオケ"] {
            if ct.contains(word), !t.contains(word) { score -= 30 }
        }
        return score
    }

    nonisolated static func normalize(_ string: String) -> String {
        var s = string.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive],
                               locale: Locale(identifier: "ja_JP"))
        // feat.以降を落とす
        for marker in ["feat.", "feat ", "featuring", "ft."] {
            if let range = s.range(of: marker) { s = String(s[..<range.lowerBound]) }
        }
        let kept = s.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
                || (0x3040...0x30FF).contains($0.value)   // かな
                || (0x4E00...0x9FFF).contains($0.value)   // 漢字
        }
        return String(String.UnicodeScalarView(kept)).lowercased()
    }

    // MARK: - 共通

    private static func http(method: String, url: String, body: Data?,
                             headers: [String: String]) async throws -> (Data, Int) {
        guard let url = URL(string: url) else { throw QError.http(0, "URL不正") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private static func jsonObject(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    private static func idString(_ value: Any?) -> String? {
        if let string = value as? String, !string.isEmpty { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func parseDate(_ string: String) -> Date? {
        guard !string.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }

    private static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func hmacBase64URL(key: String, message: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(message.utf8),
            using: SymmetricKey(data: Data(key.utf8)))
        return Data(mac).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func randomHex(_ bytes: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<bytes).map { _ in
            String(format: "%02x", UInt8.random(in: 0...255, using: &generator))
        }.joined()
    }

    // MARK: - Keychain

    private static let keychainAccount = "qobuz-session"

    private static func keychainRead() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    private static func keychainWrite(_ data: Data) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: keychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(attributes as CFDictionary, nil)
    }
}

// MARK: - 認証画面

struct QobuzAuthView: View {
    @ObservedObject private var service = QobuzService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var challengeURL: URL? = nil
    @State private var status = "読み込み中…"
    @State private var finishing = false

    var body: some View {
        NavigationStack {
            ZStack {
                if let challengeURL, !finishing {
                    QobuzWebView(url: challengeURL) { grant in
                        guard !finishing else { return }
                        finishing = true
                        status = "認証を仕上げ中…"
                        Task {
                            do {
                                try await service.completeGrant(grant)
                                dismiss()
                            } catch {
                                status = "失敗しました：\(error.localizedDescription)"
                                finishing = false
                            }
                        }
                    }
                } else {
                    VStack(spacing: 12) {
                        ProgressView().tint(.white)
                        Text(status).foregroundStyle(.white)
                            .font(.system(size: 14))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .navigationTitle("Qobuzロスレス認証")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
            .task {
                do {
                    let url = try await service.verificationURL()
                    if url.isEmpty {
                        dismiss()
                    } else if let parsed = URL(string: url) {
                        challengeURL = parsed
                    } else {
                        status = "認証ページのURLが不正でした"
                    }
                } catch {
                    status = "認証ページを開けませんでした：\(error.localizedDescription)"
                }
            }
        }
    }
}

private struct QobuzWebView: UIViewRepresentable {
    let url: URL
    let onGrant: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onGrant: onGrant) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(context.coordinator, name: "mornyeGrant")
        configuration.userContentController.addUserScript(WKUserScript(
            source: "window.MornyeGrant={postMessage:function(m){window.webkit.messageHandlers.mornyeGrant.postMessage(String(m))}};",
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent =
            "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let onGrant: (String) -> Void
        init(onGrant: @escaping (String) -> Void) { self.onGrant = onGrant }

        func userContentController(_ controller: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            if let body = message.body as? String,
               let grant = QobuzService.grant(from: body) {
                onGrant(grant)
            }
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let url = navigationAction.request.url?.absoluteString ?? ""
            if url.hasPrefix("http://") || url.hasPrefix("https://") || url.hasPrefix("about:") {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
                if let grant = QobuzService.grant(from: url) { onGrant(grant) }
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?,
                     withError error: Error) {
            if let failing = (error as NSError).userInfo[NSURLErrorFailingURLStringErrorKey] as? String,
               let grant = QobuzService.grant(from: failing) {
                onGrant(grant)
            }
        }
    }
}

// MARK: - 設定カード（ライブラリ画面）

struct QobuzSettingsCard: View {
    @ObservedObject private var service = QobuzService.shared
    @State private var showAuth = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Qobuzロスレス（FLAC）")
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                Spacer()
                Text(service.verified ? "認証済み" : "未認証")
                    .font(.system(size: 13))
                    .foregroundStyle(service.verified ? Theme.green : Theme.sub)
            }
            Toggle("見つかった曲はロスレスで再生・取り込み", isOn: $service.enabled)
                .font(.system(size: 14)).foregroundStyle(.white)
                .tint(Theme.green).frame(minHeight: 44)
            Text(service.verified
                 ? "YouTube Musicの曲も、QobuzにあればFLACで鳴らします。無ければ今まで通りです。"
                 : "最初に一度だけブラウザ確認（captcha）が必要です。")
                .font(.system(size: 13)).foregroundStyle(Theme.sub)
            if service.inCooldown, let until = service.cooldownUntil {
                Text("制限中：\(until.formatted(date: .omitted, time: .shortened))までQobuzは休止（再生・取り込みはYouTube Music側で）")
                    .font(.system(size: 12)).foregroundStyle(.orange)
            }
            if let expiry = service.expiresAt, service.verified {
                Text("認証の期限：\(expiry.formatted(date: .abbreviated, time: .shortened))")
                    .font(.system(size: 12)).foregroundStyle(Theme.sub)
            }
            HStack(spacing: 10) {
                Button {
                    showAuth = true
                } label: {
                    Text(service.verified ? "再認証する" : "認証する")
                        .font(.system(size: 15, weight: .bold))
                        .frame(maxWidth: .infinity).frame(height: 44)
                        .background(Theme.green).foregroundStyle(.black)
                        .clipShape(Capsule())
                }
                if service.verified {
                    Button {
                        service.forget()
                    } label: {
                        Text("解除")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 80, height: 44)
                            .background(Theme.card).foregroundStyle(.white)
                            .clipShape(Capsule())
                    }
                }
            }
            if !service.statusText.isEmpty {
                Text(service.statusText)
                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
            }
        }
        .padding(16)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .sheet(isPresented: $showAuth) { QobuzAuthView() }
    }
}
