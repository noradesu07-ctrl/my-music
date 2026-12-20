import Foundation
import AVFoundation
import UIKit
import ImageIO

@MainActor
final class LibraryStore: ObservableObject {
    /// App Intents / ディープリンクからも同じ実体を使う
    static let shared = LibraryStore()
    @Published var tracks: [Track] = []
    @Published var playlists: [Playlist] = []
    @Published var folders: [PlaylistFolder] = []
    @Published var history: [PlayHistoryEntry] = []
    @Published var followedArtists: [FollowedArtist] = []
    /// プライベートセッション（フェーズ3で本格利用。ONの間は履歴・再生回数を記録しない）
    @Published var privateSession: Bool =
        UserDefaults.standard.bool(forKey: "privateSession") {
        didSet { UserDefaults.standard.set(privateSession, forKey: "privateSession") }
    }
    /// アーティスト/アルバムページの表示リクエスト（ContentViewがシートで出す）
    @Published var artistRequest: ArtistRequest? = nil
    @Published var albumRequest: AlbumRequest? = nil

    var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    private var indexURL: URL { documentsURL.appendingPathComponent("library.json") }
    private var playlistsURL: URL { documentsURL.appendingPathComponent("playlists.json") }
    private var foldersURL: URL { documentsURL.appendingPathComponent("folders.json") }
    private var historyURL: URL { documentsURL.appendingPathComponent("history.json") }
    private var followedURL: URL { documentsURL.appendingPathComponent("followedArtists.json") }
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
            tracks = saved.filter {
                $0.fileName != nil || $0.streamVideoID != nil
                    || $0.streamURLString != nil || $0.spotifyURI != nil
            }
        } else {
            tracks = []
        }
        if let data = try? Data(contentsOf: playlistsURL),
           let saved = try? JSONDecoder().decode([Playlist].self, from: data) {
            playlists = saved
        }
        if let data = try? Data(contentsOf: foldersURL),
           let saved = try? JSONDecoder().decode([PlaylistFolder].self, from: data) {
            folders = saved
        }
        if let data = try? Data(contentsOf: historyURL),
           let saved = try? JSONDecoder().decode([PlayHistoryEntry].self, from: data) {
            history = saved
        }
        if let data = try? Data(contentsOf: followedURL),
           let saved = try? JSONDecoder().decode([FollowedArtist].self, from: data) {
            followedArtists = saved
        }
    }

    /// 保存は直列キューで非同期に行う（JSON化と書込でメインを止めない）。
    /// 値型のスナップショットを渡すので、順序はキューで保証される。
    private let saveQueue = DispatchQueue(label: "mymusic.library-save", qos: .utility)

    func save() {
        let tracksSnapshot = tracks
        let playlistsSnapshot = playlists
        let foldersSnapshot = folders
        let index = indexURL, playlistsFile = playlistsURL, foldersFile = foldersURL
        saveQueue.async {
            if let data = try? JSONEncoder().encode(tracksSnapshot) {
                try? data.write(to: index, options: .atomic)
            }
            if let data = try? JSONEncoder().encode(playlistsSnapshot) {
                try? data.write(to: playlistsFile, options: .atomic)
            }
            if let data = try? JSONEncoder().encode(foldersSnapshot) {
                try? data.write(to: foldersFile, options: .atomic)
            }
        }
    }

    private func saveHistory() {
        let snapshot = history
        let url = historyURL
        saveQueue.async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
    private func saveFollowed() {
        let snapshot = followedArtists
        let url = followedURL
        saveQueue.async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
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
        guard !privateSession else { return }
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
    @discardableResult
    func createPlaylist(name: String, folderID: UUID? = nil) -> Playlist {
        let playlist = Playlist(name: name, folderID: folderID)
        playlists.append(playlist)
        save()
        return playlist
    }

    // MARK: - プレイリストフォルダ
    @discardableResult
    func createFolder(name: String) -> PlaylistFolder {
        let folder = PlaylistFolder(name: name)
        folders.append(folder)
        save()
        return folder
    }

    /// フォルダを消しても中のプレイリストは消さない（フォルダなしへ戻す）
    func deleteFolder(_ folder: PlaylistFolder) {
        for i in playlists.indices where playlists[i].folderID == folder.id {
            playlists[i].folderID = nil
        }
        folders.removeAll { $0.id == folder.id }
        save()
    }

    func renameFolder(_ folder: PlaylistFolder, to name: String) {
        guard let i = folders.firstIndex(where: { $0.id == folder.id }) else { return }
        folders[i].name = name
        save()
    }

    func movePlaylist(_ playlist: Playlist, toFolder folderID: UUID?) {
        guard let i = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        playlists[i].folderID = folderID
        save()
    }

    func playlists(in folder: PlaylistFolder) -> [Playlist] {
        playlists.filter { $0.folderID == folder.id }
    }

    var unfiledPlaylists: [Playlist] {
        playlists.filter { $0.folderID == nil }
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

    /// Spotifyプレイリスト取り込み：曲をまとめて登録し、プレイリストを作る（保存は1回）。
    /// replaceExisting=trueなら同名プレイリストの中身を置き換える。
    /// 既存曲（同じid）は登録し直さず、プレイリストへの参照だけ張る。
    @discardableResult
    func importPlaylist(name: String, tracks newTracks: [Track],
                        replaceExisting: Bool) -> Playlist {
        let existingIDs = Set(tracks.map(\.id))
        let fresh = newTracks.filter { !existingIDs.contains($0.id) }
        tracks.insert(contentsOf: fresh, at: 0)
        let playlist: Playlist
        if replaceExisting,
           let i = playlists.firstIndex(where: { $0.name == name }) {
            playlists[i].trackIDs = newTracks.map(\.id)
            playlist = playlists[i]
        } else {
            playlist = Playlist(name: name, trackIDs: newTracks.map(\.id))
            playlists.append(playlist)
        }
        save()
        return playlist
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

    // MARK: - 再生履歴
    /// 曲の再生が終わった/切り替わった時にPlayerManagerから呼ばれる。
    /// 5秒未満しか聴いていない曲は履歴に残さない。
    func recordHistory(_ track: Track, listenedSeconds: Double, completed: Bool) {
        guard !privateSession else { return }
        guard completed || listenedSeconds >= 5 else { return }
        let entry = PlayHistoryEntry(
            trackID: track.id, title: track.title, artist: track.artist,
            album: track.album, artworkFileName: track.artworkFileName,
            artworkURLString: track.artworkURLString,
            streamVideoID: track.streamVideoID, hue: track.hue,
            duration: track.duration, playedAt: Date(),
            listenedSeconds: listenedSeconds, completed: completed)
        history.insert(entry, at: 0)
        if history.count > 500 { history = Array(history.prefix(500)) }
        saveHistory()
    }

    func deleteHistoryEntry(_ entry: PlayHistoryEntry) {
        history.removeAll { $0.id == entry.id }
        saveHistory()
    }

    func clearHistory() {
        history = []
        saveHistory()
    }

    /// 履歴の曲をライブラリの実データへ解決（無ければスナップショット）
    func track(for entry: PlayHistoryEntry) -> Track {
        if let id = entry.trackID, let found = tracks.first(where: { $0.id == id }) {
            return found
        }
        return entry.snapshotTrack
    }

    // MARK: - アーティストフォロー＋新着検出
    func isFollowing(_ artist: String) -> Bool {
        followedArtists.contains { $0.name == artist }
    }

    func toggleFollow(_ artist: String) {
        let name = artist.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        if isFollowing(name) {
            followedArtists.removeAll { $0.name == name }
        } else {
            followedArtists.append(FollowedArtist(name: name))
            Task { await checkNewReleases(force: true) }
        }
        saveFollowed()
    }

    var artistsWithNewReleases: [FollowedArtist] {
        followedArtists.filter { $0.newAlbumName != nil }
    }

    func markNewReleaseSeen(_ artist: String) {
        guard let i = followedArtists.firstIndex(where: { $0.name == artist }) else { return }
        if let new = followedArtists[i].newAlbumName {
            followedArtists[i].lastKnownAlbum = new
            followedArtists[i].newAlbumName = nil
            saveFollowed()
        }
    }

    /// フォロー中アーティストの最新アルバムをiTunes JPで確認し、
    /// 前回と違うアルバムが出ていたら新着として記録する（6時間に1回まで）
    func checkNewReleases(force: Bool = false) async {
        guard !followedArtists.isEmpty else { return }
        let last = UserDefaults.standard.double(forKey: "lastNewReleaseCheckAt")
        if !force, Date().timeIntervalSince1970 - last < 6 * 3600 { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970,
                                  forKey: "lastNewReleaseCheckAt")
        for artist in followedArtists {
            let albums = await MetadataService.albums(forArtist: artist.name)
            guard let newest = albums.first else { continue }
            guard let i = followedArtists.firstIndex(where: { $0.name == artist.name })
            else { continue }
            if let known = followedArtists[i].lastKnownAlbum {
                if known != newest.name, followedArtists[i].newAlbumName != newest.name {
                    followedArtists[i].newAlbumName = newest.name
                }
            } else {
                // 初回は基準だけ記録（既存アルバムを新着扱いしない）
                followedArtists[i].lastKnownAlbum = newest.name
            }
        }
        saveFollowed()
    }

    // MARK: - ピン留め（最大4件）
    var pinnedPlaylists: [Playlist] { playlists.filter(\.pinned) }
    var sortedPlaylists: [Playlist] {
        playlists.filter(\.pinned) + playlists.filter { !$0.pinned }
    }

    /// ピン留め切替。4件埋まっていて追加できない場合はfalse
    @discardableResult
    func togglePin(_ playlist: Playlist) -> Bool {
        guard let i = playlists.firstIndex(where: { $0.id == playlist.id }) else { return false }
        if playlists[i].pinned {
            playlists[i].pinned = false
        } else {
            guard pinnedPlaylists.count < 4 else { return false }
            playlists[i].pinned = true
        }
        save()
        return true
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
