import Foundation
import AVFoundation

@MainActor
final class LibraryStore: ObservableObject {
    @Published var tracks: [Track] = []

    private var indexURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("library.json")
    }
    var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    init() { load() }

    func load() {
        if let data = try? Data(contentsOf: indexURL),
           let saved = try? JSONDecoder().decode([Track].self, from: data), !saved.isEmpty {
            tracks = saved
        } else {
            tracks = Track.demo
        }
    }

    func save() {
        if let data = try? JSONEncoder().encode(tracks) {
            try? data.write(to: indexURL)
        }
    }

    /// ドキュメントピッカーで選んだファイルをDocumentsへコピーして登録
    func importFiles(_ urls: [URL]) {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let dest = documentsURL.appendingPathComponent(url.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            guard (try? FileManager.default.copyItem(at: url, to: dest)) != nil else { continue }
            Task { await register(fileURL: dest) }
        }
    }

    private func register(fileURL: URL) async {
        let asset = AVURLAsset(url: fileURL)
        var title = fileURL.deletingPathExtension().lastPathComponent
        var artist = "不明なアーティスト"
        var album = ""
        var lyrics: [LyricLine] = []
        if let items = try? await asset.load(.commonMetadata) {
            for item in items {
                guard let key = item.commonKey,
                      let value = try? await item.load(.stringValue) else { continue }
                switch key {
                case .commonKeyTitle: title = value
                case .commonKeyArtist: artist = value
                case .commonKeyAlbumName: album = value
                default: break
                }
            }
        }
        // 同名 .lrc があれば読む
        let lrcURL = fileURL.deletingPathExtension().appendingPathExtension("lrc")
        if let text = try? String(contentsOf: lrcURL, encoding: .utf8) {
            lyrics = Self.parseLRC(text)
        }
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let track = Track(title: title, artist: artist, album: album,
                          fileName: fileURL.lastPathComponent,
                          duration: duration.isFinite ? duration : 0,
                          lyrics: lyrics,
                          hue: Double(abs(title.hashValue) % 100) / 100.0)
        tracks.removeAll { $0.fileName == track.fileName }
        tracks.insert(track, at: 0)
        save()
    }

    static func parseLRC(_ text: String) -> [LyricLine] {
        var result: [LyricLine] = []
        for raw in text.split(separator: "\n") {
            let line = String(raw)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let stamp = line[line.index(after: line.startIndex)..<close]
            let parts = stamp.split(separator: ":")
            guard parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) else { continue }
            let body = String(line[line.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            if !body.isEmpty {
                result.append(LyricLine(time: m * 60 + s, text: body))
            }
        }
        return result.sorted { $0.time < $1.time }
    }
}
