import Foundation
import YouTubeKit

/// YouTubeリンクから音声ストリームを取得（端末内完結、PC不要）
/// リモートフォールバックは使わない（完全端末内抽出）。
///
/// 音質について（2026-12調査）：
///  - 無料で取れる最高は itag 251 Opus（WebM、実測おおむね130〜160kbps VBR）と
///    itag 140 AAC（m4a、128kbps）。Opusは同ビットレートでAACより効率が良い。
///  - itag 774 Opus約256kbps / 141 AAC 256kbps はYouTube Premium認証が
///    必要なため、未ログイン抽出では通常現れない。現れた場合は自動で選ぶ。
///  - iOSのAVPlayerはWebM/Opusの再生が保証されていない（Safariは可、
///    Filesは.opus可だがWebMコンテナは不安定）。そのためストリーミング再生は
///    「最高音質（Opus含む）を試し、失敗したらAACへ自動フォールバック」にする。
///  - 取り込み（ダウンロード）は最高音質（251 Opus含む）を選び、Opusは
///    libopusでデコードしてAAC 256kbpsのm4aへ変換してから既存の
///    解析・トリミング・タグ・ローカル再生パイプラインへ渡す。
///    変換に失敗した場合は最高AAC（140等）へ自動フォールバックする。
enum YouTubeService {
    struct VideoInfo {
        let videoID: String
        let title: String
        let author: String
    }

    /// 選択した音声ストリーム
    struct StreamChoice: Codable {
        let url: URL
        let itag: Int
        let label: String        // 例: "Opus 約150kbps" / "AAC 128kbps"
        let kbps: Double
        let isOpus: Bool
        let fileExtension: String
        var userAgent: String? = nil
        var contentLength: Int64 = 0
        var loudnessLUFS: Double? = nil   // 曲のラウドネス（音量統一用）
        /// 途中403の罠が無いと分かっている経路（VISIONOS）のURLか。
        /// trueならRange検証を待たずに即再生してよい
        var trusted: Bool = false
        /// URLの有効期限（googlevideoのexpire。無ければ取得から3時間）
        var expiresAt: Date? = nil

        var isExpired: Bool {
            guard let expiresAt else { return false }
            return Date() >= expiresAt.addingTimeInterval(-300)  // 5分前に切る
        }
    }

    /// googlevideo URLのexpireパラメータから有効期限を読む
    private static func expiry(of url: URL) -> Date {
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let raw = comps.queryItems?.first(where: { $0.name == "expire" })?.value,
           let epoch = Double(raw), epoch > 0 {
            return Date(timeIntervalSince1970: epoch)
        }
        return Date().addingTimeInterval(3 * 3600)
    }

    static func videoID(from urlString: String) -> String? {
        let s = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count == 11, !s.contains("/"), !s.contains(".") { return s }
        guard let url = URL(string: s) else { return nil }
        if url.host?.contains("youtu.be") == true {
            let id = url.lastPathComponent
            return id.isEmpty ? nil : id
        }
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let v = comps.queryItems?.first(where: { $0.name == "v" })?.value {
            return v
        }
        // /shorts/xxxx, /live/xxxx 形式
        let parts = url.pathComponents
        if let i = parts.firstIndex(where: { $0 == "shorts" || $0 == "live" }),
           i + 1 < parts.count {
            return parts[i + 1]
        }
        return nil
    }

    /// oEmbedでタイトル/投稿者を取得（キー不要）
    static func fetchInfo(videoID: String) async throws -> VideoInfo {
        var comps = URLComponents(string: "https://www.youtube.com/oembed")!
        comps.queryItems = [
            URLQueryItem(name: "url", value: "https://www.youtube.com/watch?v=\(videoID)"),
            URLQueryItem(name: "format", value: "json"),
        ]
        struct OEmbed: Decodable { let title: String; let author_name: String }
        let (data, _) = try await URLSession.shared.data(from: comps.url!)
        let decoded = try JSONDecoder().decode(OEmbed.self, from: data)
        return VideoInfo(videoID: videoID, title: decoded.title, author: decoded.author_name)
    }

    // MARK: - ストリーム選択

    /// itagごとの公称ビットレート（kbps）。実測値が取れない場合の代替。
    private static func nominalKbps(itag: Int) -> Double {
        switch itag {
        case 774: return 256   // Opus（Premium）
        case 141: return 256   // AAC（Premium）
        case 251: return 145   // Opus（実測130〜160）
        case 140: return 128   // AAC
        case 250: return 70    // Opus
        case 249, 139: return 48
        default: return 0
        }
    }

    /// YouTubeKit 0.4.12のITagは数値プロパティがinternalで公開APIが無い。
    /// Mirrorで内部のitag値を読み、取れなければストリームURLのitagパラメータを使う。
    private static func itagNumber(of stream: YouTubeKit.Stream) -> Int {
        for child in Mirror(reflecting: stream.itag).children
        where child.label == "itag" {
            if let value = child.value as? Int { return value }
        }
        if let comps = URLComponents(url: stream.url, resolvingAgainstBaseURL: false),
           let raw = comps.queryItems?.first(where: { $0.name == "itag" })?.value,
           let value = Int(raw) {
            return value
        }
        return 0
    }

    private static func choice(from stream: YouTubeKit.Stream) -> StreamChoice {
        let itag = itagNumber(of: stream)
        let measured = Double(stream.averageBitrate ?? stream.bitrate ?? 0) / 1000.0
        let kbps = measured > 20 ? measured : nominalKbps(itag: itag)
        let isOpus = [249, 250, 251, 774].contains(itag)
            || stream.fileExtension != .m4a
        let codec = isOpus ? "Opus" : "AAC"
        return StreamChoice(
            url: stream.url,
            itag: itag,
            label: "\(codec) 約\(Int(kbps.rounded()))kbps",
            kbps: kbps,
            isOpus: isOpus,
            fileExtension: isOpus ? "webm" : "m4a",
            expiresAt: expiry(of: stream.url))
    }

    /// 音質スコア：Opusは同ビットレートでAACより効率が良い分を補正する。
    /// 例: Opus実測130kbps → 150相当としてAAC128より優先。
    /// Opus実測110kbps → 127相当でAAC128を優先（無理にOpusにしない）。
    private static func qualityScore(_ choice: StreamChoice) -> Double {
        choice.kbps * (choice.isOpus ? 1.15 : 1.0)
    }

    /// ストリームURLキャッシュ（抽出が一番遅い）。メモリ＋ディスクに保持し、
    /// アプリ再起動後も命中させる。期限はURLのexpireを尊重し、
    /// 失敗時はfreshPlaybackChoicesが無効化して取り直す。
    private actor ChoiceCache {
        private struct DiskEntry: Codable {
            var choices: [StreamChoice]
            var savedAt: Date
        }
        var entries: [String: [StreamChoice]] = [:]
        var inflight: [String: Task<[StreamChoice], Error>] = [:]
        private var diskLoaded = false
        private var diskURL: URL {
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("streamURLCache.json")
        }
        private func loadDiskIfNeeded() {
            guard !diskLoaded else { return }
            diskLoaded = true
            guard let data = try? Data(contentsOf: diskURL),
                  let saved = try? JSONDecoder().decode([String: DiskEntry].self, from: data)
            else { return }
            for (id, entry) in saved where !entry.choices.isEmpty
                && !entry.choices.allSatisfy(\.isExpired) {
                entries[id] = entry.choices
            }
        }
        private func persistDisk() {
            let snapshot = entries.mapValues {
                DiskEntry(choices: $0, savedAt: Date())
            }
            let url = diskURL
            Task.detached(priority: .utility) {
                if let data = try? JSONEncoder().encode(snapshot) {
                    try? data.write(to: url, options: .atomic)
                }
            }
        }
        func get(_ id: String) -> [StreamChoice]? {
            loadDiskIfNeeded()
            guard let choices = entries[id], !choices.isEmpty,
                  !choices.allSatisfy(\.isExpired) else {
                if entries[id] != nil { entries[id] = nil; persistDisk() }
                return nil
            }
            return choices.filter { !$0.isExpired }
        }
        func set(_ id: String, _ choices: [StreamChoice]) {
            loadDiskIfNeeded()
            entries[id] = choices; inflight[id] = nil
            persistDisk()
        }
        func task(_ id: String) -> Task<[StreamChoice], Error>? { inflight[id] }
        func setTask(_ id: String, _ task: Task<[StreamChoice], Error>) { inflight[id] = task }
        func clearTask(_ id: String) { inflight[id] = nil }
        func remove(_ id: String) {
            loadDiskIfNeeded()
            entries[id] = nil; inflight[id] = nil
            persistDisk()
        }
    }
    private static let choiceCache = ChoiceCache()

    /// この端末でOpus/WebM再生に失敗したら覚えて、次回からAAC直行（待ち時間ゼロ）
    static var opusPlaybackUnsupported: Bool {
        get { UserDefaults.standard.bool(forKey: "opusPlaybackUnsupported") }
        set { UserDefaults.standard.set(newValue, forKey: "opusPlaybackUnsupported") }
    }

    /// 次曲などのストリームを先読み（再生開始を即時にする）。
    /// warm=falseならURL解決だけ（検索上位の2曲目以降用、帯域を食わない）。
    /// 先読みはタップした曲の抽出より優先度を下げ、競合させない。
    static func prefetch(videoID: String, warm: Bool = true,
                         priority: TaskPriority = .utility) {
        Task(priority: priority) {
            guard let choices = try? await audioChoices(videoID: videoID),
                  warm,
                  let aac = choices.filter({ !$0.isOpus }).max(by: { $0.kbps < $1.kbps })
            else { return }
            // 先頭64KBをRangeで温める：googlevideoのTTFB/CDNキャッシュを
            // タップ前に済ませ、AVPlayerの初回取得を速くする
            var req = URLRequest(url: aac.url)
            req.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
            if let ua = aac.userAgent { req.setValue(ua, forHTTPHeaderField: "User-Agent") }
            req.timeoutInterval = 8
            _ = try? await URLSession.shared.data(for: req)
        }
    }

    private static func audioChoices(videoID: String) async throws -> [StreamChoice] {
        if let hit = await choiceCache.get(videoID) { return hit }
        if let task = await choiceCache.task(videoID) { return try await task.value }
        let task = Task { try await fetchChoices(videoID: videoID) }
        await choiceCache.setTask(videoID, task)
        do {
            let choices = try await task.value
            await choiceCache.set(videoID, choices)
            return choices
        } catch {
            await choiceCache.clearTask(videoID)
            throw error
        }
    }

    /// 高速経路：複数クライアントを並行で競わせ、最初に「検証済み」URLを
    /// 返したものを使う。単一クライアント依存だとLOGIN_REQUIRED等で
    /// YouTubeKit（数秒）に落ちるため。
    /// 実測（2026-12-15）: VISIONOS/IOS/ANDROIDは直接URL取得可。
    /// ANDROID_VRは約1.2MB先で403になる罠があるため使わない。
    /// 検証は1.5MB付近（ファイル長の半分まで）のRange取得で行い、
    /// 「途中から403」型のURLを選ばないことを保証する。
    private struct ClientSpec {
        let headerID: String
        let version: String
        let userAgent: String
        let client: [String: Any]
        /// 途中403の罠が無い経路か（VISIONOSのみtrue。検証免除で即再生）
        var trusted: Bool = false
        /// レース開始の遅延（VISIONOSを先行させ、他は予備に回す）
        var startDelay: Double = 0
    }
    private static let visionUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
    private static let clientSpecs: [ClientSpec] = [
        ClientSpec(headerID: "101", version: "1.02", userAgent: visionUA, client: [
            "clientName": "VISIONOS", "clientVersion": "1.02",
            "deviceMake": "Apple", "deviceModel": "RealityDevice17,1",
            "osName": "visionOS", "osVersion": "26.5.23O471",
        ], trusted: true),
        ClientSpec(headerID: "5", version: "20.10.4",
                   userAgent: "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X)",
                   client: [
            "clientName": "IOS", "clientVersion": "20.10.4",
            "deviceMake": "Apple", "deviceModel": "iPhone16,2",
            "osName": "iOS", "osVersion": "18.3.2.22D82",
        ], startDelay: 0.25),
        ClientSpec(headerID: "3", version: "20.10.38",
                   userAgent: "com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip",
                   client: [
            "clientName": "ANDROID", "clientVersion": "20.10.38",
            "osName": "Android", "osVersion": "14", "androidSdkVersion": 34,
        ], startDelay: 0.5),
    ]

    private static func fetchChoicesDirect(videoID: String,
                                           spec: ClientSpec) async throws -> [StreamChoice] {
        var client = spec.client
        client["hl"] = "ja"; client["gl"] = "JP"; client["userAgent"] = spec.userAgent
        if let visitor = UserDefaults.standard.string(forKey: "ytVisitorData") {
            client["visitorData"] = visitor
        }
        let body: [String: Any] = [
            "context": ["client": client], "videoId": videoID,
            "contentCheckOk": true, "racyCheckOk": true,
        ]
        var request = URLRequest(url: URL(string:
            "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(spec.headerID, forHTTPHeaderField: "X-Youtube-Client-Name")
        request.setValue(spec.version, forHTTPHeaderField: "X-Youtube-Client-Version")
        request.setValue(spec.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.youtube.com/tv", forHTTPHeaderField: "Referer")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw NSError(domain: "MyMusic", code: 5,
            userInfo: [NSLocalizedDescriptionKey: "高速抽出に失敗しました"]) }
        if let visitor = (json["responseContext"] as? [String: Any])?["visitorData"] as? String {
            UserDefaults.standard.set(visitor, forKey: "ytVisitorData")
        }
        let status = (json["playabilityStatus"] as? [String: Any])?["status"] as? String
        // playerConfig.audioConfigから曲のラウドネス(LUFS)を取る
        let audioConfig = (json["playerConfig"] as? [String: Any])?["audioConfig"]
            as? [String: Any]
        let loudnessTarget = (audioConfig?["loudnessTargetLkfs"] as? Double) ?? -14
        var trackLUFS: Double? =
            (audioConfig?["trackAbsoluteLoudnessLkfs"] as? Double)
            ?? (audioConfig?["perceptualLoudnessDb"] as? Double)
            ?? (audioConfig?["loudnessDb"] as? Double).map { $0 + loudnessTarget }
        if let v = trackLUFS, !(v > -40 && v < 0) { trackLUFS = nil }
        let formats = (json["streamingData"] as? [String: Any])?["adaptiveFormats"]
            as? [[String: Any]] ?? []
        var choices: [StreamChoice] = []
        for f in formats {
            guard let mime = f["mimeType"] as? String, mime.hasPrefix("audio"),
                  let urlString = f["url"] as? String, let url = URL(string: urlString),
                  let itag = f["itag"] as? Int else { continue }
            let bps = (f["averageBitrate"] as? Double) ?? (f["bitrate"] as? Double) ?? 0
            let kbps = bps > 20_000 ? bps / 1000 : nominalKbps(itag: itag)
            let isOpus = mime.contains("opus") || [249, 250, 251, 774].contains(itag)
            // format単位のloudnessDbがあればそちらを優先（目標からの差分）
            var formatLUFS = (f["loudnessDb"] as? Double).map { $0 + loudnessTarget }
            if let v = formatLUFS, !(v > -40 && v < 0) { formatLUFS = nil }
            choices.append(StreamChoice(
                url: url, itag: itag,
                label: "\(isOpus ? "Opus" : "AAC") 約\(Int(kbps.rounded()))kbps",
                kbps: kbps, isOpus: isOpus,
                fileExtension: isOpus ? "webm" : "m4a",
                userAgent: spec.userAgent,
                contentLength: Int64(f["contentLength"] as? String ?? "") ?? 0,
                loudnessLUFS: formatLUFS ?? trackLUFS,
                trusted: spec.trusted,
                expiresAt: expiry(of: url)))
        }
        guard status == "OK", !choices.isEmpty else {
            throw NSError(domain: "MyMusic", code: 6,
                userInfo: [NSLocalizedDescriptionKey: "高速抽出で再生できませんでした（\(status ?? "不明")）"])
        }
        return choices
    }

    /// URLが本当に取れるか、再生60秒付近のRange 1KBで検証する。
    /// 先頭だけ取れて途中403になるURLを弾く（信頼経路では呼ばない）。
    private static func verify(_ choices: [StreamChoice]) async -> Bool {
        let probe = choices.filter { !$0.isOpus }.max(by: { $0.kbps < $1.kbps })
            ?? choices.max(by: { qualityScore($0) < qualityScore($1) })
        guard let probe else { return false }
        // 60秒付近のバイト位置（kbps→bytes/sec換算）。短い曲は終盤手前まで
        var offset = Int64(max(probe.kbps, 64) * 1000 / 8 * 60)
        if probe.contentLength > 0 {
            offset = min(offset, max(0, probe.contentLength * 2 / 3))
        }
        var req = URLRequest(url: probe.url)
        req.setValue("bytes=\(offset)-\(offset + 1023)", forHTTPHeaderField: "Range")
        if let ua = probe.userAgent { req.setValue(ua, forHTTPHeaderField: "User-Agent") }
        req.timeoutInterval = 4
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (code == 206 || code == 200) && !data.isEmpty
        } catch {
            return false
        }
    }

    private static func fetchChoices(videoID: String) async throws -> [StreamChoice] {
        // VISIONOS先行レース：信頼経路（VISIONOS）は検証を待たず即採用し、
        // 予備クライアントだけ60秒付近のRange検証を通ったものを採用する。
        // 403等で失敗した場合はストール復旧のfresh URL再取得が担保する
        let raced: [StreamChoice]? = await withTaskGroup(
            of: [StreamChoice]?.self
        ) { group in
            for spec in clientSpecs {
                group.addTask {
                    if spec.startDelay > 0 {
                        try? await Task.sleep(
                            nanoseconds: UInt64(spec.startDelay * 1_000_000_000))
                        guard !Task.isCancelled else { return nil }
                    }
                    guard let choices = try? await fetchChoicesDirect(
                        videoID: videoID, spec: spec) else { return nil }
                    if spec.trusted { return choices }
                    return await verify(choices) ? choices : nil
                }
            }
            for await result in group {
                if let result {
                    group.cancelAll()
                    return result
                }
            }
            return nil
        }
        if let raced { return raced }
        // 全滅時のみYouTubeKit（遅いが確実な経路）
        let streams = try await YouTube(videoID: videoID).streams
        let choices = streams.filterAudioOnly().map { choice(from: $0) }
        guard !choices.isEmpty else {
            throw NSError(domain: "MyMusic", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "音声ストリームが見つかりませんでした"])
        }
        return choices
    }

    /// ストリーミング再生用：再生開始の速さ最優先でAAC直行。
    /// Opus/WebMはAVPlayerで開けない場合があり、試行＋フォールバック待ちが
    /// 再生開始を数秒遅らせるため使わない（取り込みは従来通りOpus最高音質）。
    static func playbackChoices(videoID: String) async throws
        -> (primary: StreamChoice, fallback: StreamChoice?) {
        let choices = try await audioChoices(videoID: videoID)
        let aacChoices = choices.filter { !$0.isOpus }
        // 音質設定：節約=最も低いAAC、標準/高音質=最も高いAAC
        // （OpusはAVPlayer再生が不安定なため従来通り使わない）
        if AppSettings.effectiveStreamingQuality == 0,
           let low = aacChoices.min(by: { $0.kbps < $1.kbps }) {
            return (low, nil)
        }
        if let aac = aacChoices.max(by: { $0.kbps < $1.kbps }) {
            return (aac, nil)
        }
        return (choices.max(by: { qualityScore($0) < qualityScore($1) })!, nil)
    }

    /// 取り込み用：最高音質を第一候補、最高AACをフォールバックに返す。
    /// 第一候補がAAC（141等）の場合はフォールバックなし。
    static func downloadChoices(videoID: String) async throws
        -> (primary: StreamChoice, fallback: StreamChoice?) {
        let choices = try await audioChoices(videoID: videoID)
        // ダウンロード音質「節約」：最も低いAACだけを使う
        if AppSettings.qualityDownload == 0,
           let low = choices.filter({ !$0.isOpus }).min(by: { $0.kbps < $1.kbps }) {
            return (low, nil)
        }
        let primary = choices.max(by: { qualityScore($0) < qualityScore($1) })!
        if primary.isOpus {
            let fallback = choices.filter { !$0.isOpus }
                .max(by: { $0.kbps < $1.kbps })
            return (primary, fallback)
        }
        return (primary, nil)
    }

    /// 再生が止まった時の再試行用：キャッシュを捨てて新規URLを取り直す
    static func freshPlaybackChoices(videoID: String) async throws
        -> (primary: StreamChoice, fallback: StreamChoice?) {
        await choiceCache.remove(videoID)
        return try await playbackChoices(videoID: videoID)
    }

    /// 互換用：再生の第一候補URL
    static func audioStreamURL(videoID: String) async throws -> URL {
        try await playbackChoices(videoID: videoID).primary.url
    }

    /// バックグラウンドでダウンロードしてDocuments内のファイルURLと音質表示を返す。
    /// アプリを離れてもダウンロードが続く。
    /// Opusが最高音質の場合はWebMを落としてAAC 256kbpsのm4aへ変換し、
    /// 変換に失敗したらAACストリームを落とし直す。
    static func downloadAudio(videoID: String,
                              progress: @escaping (Double) -> Void)
        async throws -> (url: URL, qualityLabel: String, loudnessLUFS: Double?) {
        let choices = try await downloadChoices(videoID: videoID)
        let documents = FileManager.default.urls(for: .documentDirectory,
                                                 in: .userDomainMask)[0]
        let downloads = documents.appendingPathComponent("Downloads", isDirectory: true)

        func download(_ choice: StreamChoice) async throws -> URL {
            let ext = choice.fileExtension.isEmpty ? "m4a" : choice.fileExtension
            let dest = downloads.appendingPathComponent("yt-\(videoID).\(ext)")
            return try await BackgroundDownloader.shared.download(
                from: choice.url, to: dest, userAgent: choice.userAgent,
                progress: progress)
        }

        let primary = choices.primary
        if primary.isOpus {
            do {
                let webm = try await download(primary)
                let m4a = downloads.appendingPathComponent("yt-\(videoID).m4a")
                try await OpusImporter.convertWebMOpusToM4A(source: webm,
                                                            destination: m4a)
                try? FileManager.default.removeItem(at: webm)
                return (m4a, "\(primary.label) → AAC 256kbps", primary.loudnessLUFS)
            } catch {
                guard let fallback = choices.fallback else { throw error }
                let url = try await download(fallback)
                return (url, fallback.label, fallback.loudnessLUFS)
            }
        }
        let url = try await download(primary)
        return (url, primary.label, primary.loudnessLUFS)
    }
}
