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

    static func searchSongs(query: String) async throws -> [Song] {
        var comps = URLComponents(string: "https://music.youtube.com/youtubei/v1/search")!
        comps.queryItems = [
            URLQueryItem(name: "key", value: apiKey),
            URLQueryItem(name: "prettyPrint", value: "false"),
        ]
        var request = URLRequest(url: comps.url!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("67", forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        request.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue("https://music.youtube.com/", forHTTPHeaderField: "Referer")
        let body: [String: Any] = [
            "context": ["client": [
                "clientName": "WEB_REMIX",
                "clientVersion": clientVersion,
                "hl": "ja", "gl": "JP",
            ]],
            "query": query,
            "params": songsParams,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "MyMusic", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "YouTube Music検索に失敗しました"])
        }
        let json = try JSONSerialization.jsonObject(with: data)
        var items: [[String: Any]] = []
        collectRenderers(json, into: &items)
        var seen = Set<String>()
        return items.compactMap { parse($0) }.filter { seen.insert($0.videoID).inserted }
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
                of: #"=w\d+-h\d+"#, with: "=w544-h544", options: .regularExpression)
            artworkURL = URL(string: big)
        }
        return Song(videoID: videoID, title: title, artist: artist,
                    album: album, duration: duration, artworkURL: artworkURL)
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
    private let monitor = NWPathMonitor()

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in self?.isOnline = path.status == .satisfied }
        }
        monitor.start(queue: DispatchQueue(label: "network-monitor"))
    }
}
