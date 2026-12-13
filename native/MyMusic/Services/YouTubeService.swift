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
///  - 取り込み（ダウンロード）は波形解析・トリミング・タグ埋め込み・
///    ローカル再生がAVFoundation前提のため、最高のAAC（141>140>139）を選ぶ。
///    Opusしか無い場合のみWebMのまま保存する。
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

    private static func audioChoices(videoID: String) async throws -> [StreamChoice] {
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
        let primary = choices.max(by: { qualityScore($0) < qualityScore($1) })!
        if primary.isOpus {
            let fallback = choices.filter { !$0.isOpus }
                .max(by: { $0.kbps < $1.kbps })
            return (primary, fallback)
        }
        return (primary, nil)
    }

    /// 取り込み用：解析・トリミング・ローカル再生が確実な最高AAC。
    /// AACが無ければ最高音質（Opus/WebM）をそのまま返す。
    static func downloadChoice(videoID: String) async throws -> StreamChoice {
        let choices = try await audioChoices(videoID: videoID)
        if let aac = choices.filter({ !$0.isOpus }).max(by: { $0.kbps < $1.kbps }) {
            return aac
        }
        return choices.max(by: { qualityScore($0) < qualityScore($1) })!
    }

    /// 互換用：再生の第一候補URL
    static func audioStreamURL(videoID: String) async throws -> URL {
        try await playbackChoices(videoID: videoID).primary.url
    }

    /// バックグラウンドでダウンロードしてDocuments内のファイルURLと音質表示を返す。
    /// アプリを離れてもダウンロードが続く。
    static func downloadAudio(videoID: String,
                              progress: @escaping (Double) -> Void)
        async throws -> (url: URL, qualityLabel: String) {
        let choice = try await downloadChoice(videoID: videoID)
        let documents = FileManager.default.urls(for: .documentDirectory,
                                                 in: .userDomainMask)[0]
        let ext = choice.fileExtension.isEmpty ? "m4a" : choice.fileExtension
        let dest = documents
            .appendingPathComponent("Downloads", isDirectory: true)
            .appendingPathComponent("yt-\(videoID).\(ext)")
        let url = try await BackgroundDownloader.shared.download(
            from: choice.url, to: dest, progress: progress)
        return (url, choice.label)
    }
}
