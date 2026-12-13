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
    struct StreamChoice {
        let url: URL
        let itag: Int
        let label: String        // 例: "Opus 約150kbps" / "AAC 128kbps"
        let kbps: Double
        let isOpus: Bool
        let fileExtension: String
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
            fileExtension: isOpus ? "webm" : "m4a")
    }

    /// 音質スコア：Opusは同ビットレートでAACより効率が良い分を補正する。
    /// 例: Opus実測130kbps → 150相当としてAAC128より優先。
    /// Opus実測110kbps → 127相当でAAC128を優先（無理にOpusにしない）。
    private static func qualityScore(_ choice: StreamChoice) -> Double {
        choice.kbps * (choice.isOpus ? 1.15 : 1.0)
    }

    /// ストリームURLキャッシュ（抽出が一番遅い。URLは数時間有効なので3時間保持）
    private actor ChoiceCache {
        var entries: [String: (choices: [StreamChoice], at: Date)] = [:]
        var inflight: [String: Task<[StreamChoice], Error>] = [:]
        func get(_ id: String) -> [StreamChoice]? {
            guard let e = entries[id], Date().timeIntervalSince(e.at) < 3 * 3600 else { return nil }
            return e.choices
        }
        func set(_ id: String, _ choices: [StreamChoice]) {
            entries[id] = (choices, Date()); inflight[id] = nil
        }
        func task(_ id: String) -> Task<[StreamChoice], Error>? { inflight[id] }
        func setTask(_ id: String, _ task: Task<[StreamChoice], Error>) { inflight[id] = task }
        func clearTask(_ id: String) { inflight[id] = nil }
    }
    private static let choiceCache = ChoiceCache()

    /// この端末でOpus/WebM再生に失敗したら覚えて、次回からAAC直行（待ち時間ゼロ）
    static var opusPlaybackUnsupported: Bool {
        get { UserDefaults.standard.bool(forKey: "opusPlaybackUnsupported") }
        set { UserDefaults.standard.set(newValue, forKey: "opusPlaybackUnsupported") }
    }

    /// 次曲などのストリームを先読み（再生開始を即時にする）
    static func prefetch(videoID: String) {
        Task(priority: .utility) { _ = try? await audioChoices(videoID: videoID) }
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

    private static func fetchChoices(videoID: String) async throws -> [StreamChoice] {
        let streams = try await YouTube(videoID: videoID).streams
        let choices = streams.filterAudioOnly().map { choice(from: $0) }
        guard !choices.isEmpty else {
            throw NSError(domain: "MyMusic", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "音声ストリームが見つかりませんでした"])
        }
        return choices
    }

    /// ストリーミング再生用：最高音質を第一候補、AACをフォールバックに返す。
    /// 第一候補がAACの場合はフォールバックなし。
    static func playbackChoices(videoID: String) async throws
        -> (primary: StreamChoice, fallback: StreamChoice?) {
        let choices = try await audioChoices(videoID: videoID)
        // Opus再生不可を覚えている端末ではAAC直行（フォールバック待ちを無くす）
        if opusPlaybackUnsupported,
           let aac = choices.filter({ !$0.isOpus }).max(by: { $0.kbps < $1.kbps }) {
            return (aac, nil)
        }
        let primary = choices.max(by: { qualityScore($0) < qualityScore($1) })!
        if primary.isOpus {
            let fallback = choices.filter { !$0.isOpus }
                .max(by: { $0.kbps < $1.kbps })
            return (primary, fallback)
        }
        return (primary, nil)
    }

    /// 取り込み用：最高音質を第一候補、最高AACをフォールバックに返す。
    /// 第一候補がAAC（141等）の場合はフォールバックなし。
    static func downloadChoices(videoID: String) async throws
        -> (primary: StreamChoice, fallback: StreamChoice?) {
        let choices = try await audioChoices(videoID: videoID)
        let primary = choices.max(by: { qualityScore($0) < qualityScore($1) })!
        if primary.isOpus {
            let fallback = choices.filter { !$0.isOpus }
                .max(by: { $0.kbps < $1.kbps })
            return (primary, fallback)
        }
        return (primary, nil)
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
        async throws -> (url: URL, qualityLabel: String) {
        let choices = try await downloadChoices(videoID: videoID)
        let documents = FileManager.default.urls(for: .documentDirectory,
                                                 in: .userDomainMask)[0]
        let downloads = documents.appendingPathComponent("Downloads", isDirectory: true)

        func download(_ choice: StreamChoice) async throws -> URL {
            let ext = choice.fileExtension.isEmpty ? "m4a" : choice.fileExtension
            let dest = downloads.appendingPathComponent("yt-\(videoID).\(ext)")
            return try await BackgroundDownloader.shared.download(
                from: choice.url, to: dest, progress: progress)
        }

        let primary = choices.primary
        if primary.isOpus {
            do {
                let webm = try await download(primary)
                let m4a = downloads.appendingPathComponent("yt-\(videoID).m4a")
                try await OpusImporter.convertWebMOpusToM4A(source: webm,
                                                            destination: m4a)
                try? FileManager.default.removeItem(at: webm)
                return (m4a, "\(primary.label) → AAC 256kbps")
            } catch {
                guard let fallback = choices.fallback else { throw error }
                let url = try await download(fallback)
                return (url, fallback.label)
            }
        }
        let url = try await download(primary)
        return (url, primary.label)
    }
}
