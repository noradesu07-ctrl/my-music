import Foundation
import YouTubeKit

/// YouTubeリンクから音声ストリームを取得（端末内完結、PC不要）
/// リモートフォールバックは使わない（完全端末内抽出）。
enum YouTubeService {
    struct VideoInfo {
        let videoID: String
        let title: String
        let author: String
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

    /// 最高音質のm4a音声ストリームURLを取得（itag 140想定、AAC）
    static func audioStreamURL(videoID: String) async throws -> URL {
        let streams = try await YouTube(videoID: videoID).streams
        let stream = streams.filterAudioOnly()
            .filter { $0.fileExtension == .m4a }
            .highestAudioBitrateStream()
            ?? streams.filterAudioOnly().highestAudioBitrateStream()
        guard let stream else {
            throw NSError(domain: "MyMusic", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "音声ストリームが見つかりませんでした"])
        }
        return stream.url
    }

    /// ダウンロードして一時ファイルURLを返す（進捗0...1）
    static func downloadAudio(videoID: String,
                              progress: @escaping (Double) -> Void) async throws -> URL {
        let remote = try await audioStreamURL(videoID: videoID)
        let (temp, response) = try await URLSession.shared.download(from: remote)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "MyMusic", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "ダウンロードに失敗しました"])
        }
        progress(1.0)
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("yt-\(videoID).m4a")
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: temp, to: dest)
        return dest
    }
}
