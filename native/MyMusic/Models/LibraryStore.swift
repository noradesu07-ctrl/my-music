import Foundation
import AVFoundation
import UIKit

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
           let saved = try? JSONDecoder().decode([Track].self, from: data), !saved.isEmpty {
            tracks = saved
        } else {
            tracks = Track.demo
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

    // MARK: - ジャケット
    func saveArtwork(_ data: Data, for trackID: UUID) -> String? {
        let name = trackID.uuidString + ".jpg"
        let url = artworkDirectory.appendingPathComponent(name)
        guard (try? data.write(to: url)) != nil else { return nil }
        return name
    }

    func artworkImage(for track: Track) -> UIImage? {
        guard let name = track.artworkFileName else { return nil }
        return UIImage(contentsOfFile: artworkDirectory.appendingPathComponent(name).path)
    }

    // MARK: - ファイル取り込み
    /// ドキュメントピッカーで選んだファイルをDocumentsへコピーして登録。
    /// 候補検索・歌詞取得まで自動で行う（失敗しても曲自体は登録）。
    func importFiles(_ urls: [URL]) {
        // 先に .lrc を配置してから音声を登録
        let sorted = urls.sorted { $0.pathExtension.lowercased() == "lrc"
            && $1.pathExtension.lowercased() != "lrc" }
        for url in sorted {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let dest = documentsURL.appendingPathComponent(url.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            guard (try? FileManager.default.copyItem(at: url, to: dest)) != nil else { continue }
            if dest.pathExtension.lowercased() != "lrc" {
                Task { await register(fileURL: dest) }
            }
        }
    }

    private func register(fileURL: URL) async {
        let asset = AVURLAsset(url: fileURL)
        var title = fileURL.deletingPathExtension().lastPathComponent
        var artist = "不明なアーティスト"
        var album = ""
        var artworkData: Data? = nil
        if let items = try? await asset.load(.commonMetadata) {
            for item in items {
                guard let key = item.commonKey else { continue }
                if key == .commonKeyArtwork {
                    artworkData = try? await item.load(.dataValue)
                    continue
                }
                guard let value = try? await item.load(.stringValue) else { continue }
                switch key {
                case .commonKeyTitle: title = value
                case .commonKeyArtist: artist = value
                case .commonKeyAlbumName: album = value
                default: break
                }
            }
        }
        if artist == "不明なアーティスト" {
            let guess = MetadataService.guess(from: title)
            if !guess.artist.isEmpty { artist = guess.artist; title = guess.title }
        }
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        var track = Track(title: title, artist: artist, album: album,
                          fileName: fileURL.lastPathComponent,
                          duration: duration.isFinite ? duration : 0,
                          hue: Double(abs(title.hashValue) % 100) / 100.0)
        // 同名 .lrc
        let lrcURL = fileURL.deletingPathExtension().appendingPathExtension("lrc")
        if let text = try? String(contentsOf: lrcURL, encoding: .utf8) {
            track.lyrics = LyricsService.parseLRC(text)
            track.plainLyrics = track.lyrics.map(\.text).joined(separator: "\n")
        }
        if let artworkData {
            track.artworkFileName = saveArtwork(artworkData, for: track.id)
        }
        // 候補・歌詞の自動取得（ジャケット/歌詞が無い場合）
        if track.artworkFileName == nil || track.lyrics.isEmpty {
            let candidates = (try? await MetadataService.search(title: title, artist: artist)) ?? []
            if let best = MetadataService.best(from: candidates, title: title,
                                               artist: artist, duration: track.duration) {
                if track.album.isEmpty { track.album = best.album }
                track.genre = best.genre
                track.year = best.year
                track.trackNumber = best.trackNumber
                if track.artworkFileName == nil, let artURL = best.artworkURL,
                   let data = await MetadataService.downloadArtwork(artURL) {
                    track.artworkFileName = saveArtwork(data, for: track.id)
                    artworkData = data
                }
            }
            if track.lyrics.isEmpty {
                let fetched = await LyricsService.fetch(title: track.title, artist: track.artist,
                                                        album: track.album, duration: track.duration)
                track.lyrics = fetched.synced
                track.plainLyrics = fetched.plain
            }
        }
        // タグ・LRC書き戻し（MP3のみタグ、LRCは全形式）
        try? TagWriter.writeMP3Tags(to: fileURL, track: track, artworkData: artworkData)
        TagWriter.writeLRC(for: track, beside: fileURL)
        add(track)
    }
}
