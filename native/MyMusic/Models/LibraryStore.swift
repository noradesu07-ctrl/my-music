import Foundation
import AVFoundation
import UIKit
import ImageIO

@MainActor
final class LibraryStore: ObservableObject {
    @Published var tracks: [Track] = []
    @Published var playlists: [Playlist] = []

    var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    private var indexURL: URL { documentsURL.appendingPathComponent("library.json") }
    private var playlistsURL: URL { documentsURL.appendingPathComponent("playlists.json") }
    var artworkDirectory: URL {
        let dir = documentsURL.appendingPathComponent("Artwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    init() { load() }

    func load() {
        if let data = try? Data(contentsOf: indexURL),
           let saved = try? JSONDecoder().decode([Track].self, from: data) {
            // v0.2以前のデモ曲（fileNameなし）は移行時に除去。初回起動は空ライブラリ
            tracks = saved.filter { $0.fileName != nil }
        } else {
            tracks = []
        }
        if let data = try? Data(contentsOf: playlistsURL),
           let saved = try? JSONDecoder().decode([Playlist].self, from: data) {
            playlists = saved
        }
    }

    func save() {
        if let data = try? JSONEncoder().encode(tracks) { try? data.write(to: indexURL) }
        if let data = try? JSONEncoder().encode(playlists) { try? data.write(to: playlistsURL) }
    }

    // MARK: - 曲操作
    func add(_ track: Track) {
        tracks.removeAll { $0.fileName != nil && $0.fileName == track.fileName }
        tracks.insert(track, at: 0)
        save()
    }

    func update(_ track: Track) {
        guard let i = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        tracks[i] = track
        save()
    }

    func delete(_ track: Track) {
        tracks.removeAll { $0.id == track.id }
        for i in playlists.indices {
            playlists[i].trackIDs.removeAll { $0 == track.id }
        }
        if let name = track.fileName {
            try? FileManager.default.removeItem(at: documentsURL.appendingPathComponent(name))
            try? FileManager.default.removeItem(
                at: documentsURL.appendingPathComponent(name)
                    .deletingPathExtension().appendingPathExtension("lrc"))
        }
        if let art = track.artworkFileName {
            try? FileManager.default.removeItem(at: artworkDirectory.appendingPathComponent(art))
        }
        save()
    }

    func toggleLike(_ track: Track) {
        guard let i = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        tracks[i].liked.toggle()
        save()
    }

    func recordPlay(_ track: Track) {
        guard let i = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        tracks[i].playCount += 1
        tracks[i].lastPlayedAt = Date()
        save()
    }

    var favorites: [Track] { tracks.filter(\.liked) }
    var recentlyPlayed: [Track] {
        tracks.filter { $0.lastPlayedAt != nil }
            .sorted { ($0.lastPlayedAt ?? .distantPast) > ($1.lastPlayedAt ?? .distantPast) }
    }
    var recentlyAdded: [Track] { tracks.sorted { $0.addedAt > $1.addedAt } }

    // MARK: - プレイリスト
    func createPlaylist(name: String) {
        playlists.append(Playlist(name: name))
        save()
    }

    func deletePlaylist(_ playlist: Playlist) {
        playlists.removeAll { $0.id == playlist.id }
        save()
    }

    func renamePlaylist(_ playlist: Playlist, to name: String) {
        guard let i = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        playlists[i].name = name
        save()
    }

    func addToPlaylist(_ track: Track, playlist: Playlist) {
        guard let i = playlists.firstIndex(where: { $0.id == playlist.id }),
              !playlists[i].trackIDs.contains(track.id) else { return }
        playlists[i].trackIDs.append(track.id)
        save()
    }

    func removeFromPlaylist(_ track: Track, playlist: Playlist) {
        guard let i = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        playlists[i].trackIDs.removeAll { $0 == track.id }
        save()
    }

    func tracks(in playlist: Playlist) -> [Track] {
        playlist.trackIDs.compactMap { id in tracks.first { $0.id == id } }
    }

    /// プレイリスト内の並び替え（ListのonMove用）
    func moveInPlaylist(_ playlist: Playlist, from source: IndexSet, to destination: Int) {
        guard let i = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        playlists[i].trackIDs.move(fromOffsets: source, toOffset: destination)
        save()
    }

    // MARK: - ジャケット
    private var artworkCache: [String: UIImage] = [:]

    func saveArtwork(_ data: Data, for trackID: UUID) -> String? {
        let name = trackID.uuidString + ".jpg"
        let url = artworkDirectory.appendingPathComponent(name)
        guard (try? data.write(to: url)) != nil else { return nil }
        artworkCache = artworkCache.filter { !$0.key.hasPrefix(name) }
        ArtworkColor.invalidate(trackID: trackID)
        return name
    }

    /// 表示サイズに合わせて縮小デコード（原寸を毎行デコードしない）
    func artworkImage(for track: Track, maxPixel: Int = 256) -> UIImage? {
        guard let name = track.artworkFileName else { return nil }
        let bucket = maxPixel <= 160 ? 160 : (maxPixel <= 512 ? 512 : 1024)
        let key = "\(name)@\(bucket)"
        if let cached = artworkCache[key] { return cached }
        let url = artworkDirectory.appendingPathComponent(name)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: bucket,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary) else { return nil }
        let image = UIImage(cgImage: cg)
        if artworkCache.count > 120 { artworkCache.removeAll() }
        artworkCache[key] = image
        return image
    }

    /// ジャケット実画像から抽出した色パレット（曲ごとにキャッシュ）
    func palette(for track: Track) -> ArtworkPalette {
        ArtworkColor.palette(for: track, image: artworkImage(for: track))
    }

    // MARK: - ファイル取り込み
    /// 選んだファイルをDocumentsへコピーし、音声ファイルURLを返す。
    /// 登録は候補選択フロー（ImportPipeline）でユーザーが確認してから行う。
    func copyImportFiles(_ urls: [URL]) -> [URL] {
        let sorted = urls.sorted { $0.pathExtension.lowercased() == "lrc"
            && $1.pathExtension.lowercased() != "lrc" }
        var audio: [URL] = []
        for url in sorted {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let dest = documentsURL.appendingPathComponent(url.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            guard (try? FileManager.default.copyItem(at: url, to: dest)) != nil else { continue }
            if dest.pathExtension.lowercased() != "lrc" { audio.append(dest) }
        }
        return audio
    }
}
