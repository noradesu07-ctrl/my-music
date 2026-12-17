import Foundation

/// プレイリストの書き出し/取り込み/Blend（共同編集の代替）。
/// 音源ファイル自体は含めず、曲の情報とストリーミングIDだけをJSONで渡す。
/// 取り込み側ではライブラリ内の同名曲に紐付け、無ければストリーミング曲として追加する。
struct PlaylistExport: Codable {
    struct Item: Codable {
        var title: String
        var artist: String
        var album: String = ""
        var duration: Double = 0
        var streamVideoID: String? = nil
        var streamURLString: String? = nil
        var artworkURLString: String? = nil
        var qobuzTrackID: String? = nil
    }
    var version: Int = 1
    var name: String
    var exportedAt: Date = Date()
    var tracks: [Item] = []
}

enum PlaylistShare {
    /// 書き出しJSONを一時ファイルに作ってURLを返す（共有シート用）
    @MainActor
    static func exportFile(playlist: Playlist, library: LibraryStore) throws -> URL {
        let items: [PlaylistExport.Item] = library.tracks(in: playlist).map { track in
            PlaylistExport.Item(
                title: track.title, artist: track.artist, album: track.album,
                duration: track.duration, streamVideoID: track.streamVideoID,
                streamURLString: track.streamURLString,
                artworkURLString: track.artworkURLString,
                qobuzTrackID: track.qobuzTrackID)
        }
        let export = PlaylistExport(name: playlist.name, tracks: items)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(export)
        let safeName = playlist.name
            .components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|"))
            .joined(separator: "_")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(safeName.isEmpty ? "playlist" : safeName).mymusic.json")
        try data.write(to: url)
        return url
    }

    struct ImportResult {
        var playlistName: String
        var matched: Int = 0      // ライブラリ内の曲に紐付いた数
        var addedStreaming: Int = 0
        var skipped: Int = 0      // 音源が無くて入れられなかった数
    }

    /// 取り込み：新しいプレイリストとして追加する。
    /// 同名曲はライブラリの実データへ、ストリームIDがある曲は
    /// ストリーミング曲としてライブラリへ追加してから紐付ける。
    @MainActor
    static func importFile(url: URL, library: LibraryStore) throws -> ImportResult {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let export = try decoder.decode(PlaylistExport.self, from: data)

        var result = ImportResult(playlistName: export.name)
        var trackIDs: [UUID] = []
        for item in export.tracks {
            let key = item.title.lowercased() + "\u{1}" + item.artist.lowercased()
            if let existing = library.tracks.first(where: {
                $0.title.lowercased() + "\u{1}" + $0.artist.lowercased() == key
            }) {
                trackIDs.append(existing.id)
                result.matched += 1
                continue
            }
            guard item.streamVideoID != nil || item.qobuzTrackID != nil
                    || item.streamURLString != nil else {
                result.skipped += 1
                continue
            }
            var track = Track(title: item.title, artist: item.artist,
                              album: item.album, duration: item.duration)
            track.streamVideoID = item.streamVideoID
            track.streamURLString = item.streamURLString
            track.artworkURLString = item.artworkURLString
            track.qobuzTrackID = item.qobuzTrackID
            library.add(track)
            trackIDs.append(track.id)
            result.addedStreaming += 1
        }
        let playlist = library.createPlaylist(
            name: export.name.isEmpty ? "取り込んだプレイリスト" : export.name)
        if let i = library.playlists.firstIndex(where: { $0.id == playlist.id }) {
            library.playlists[i].trackIDs = trackIDs
            library.save()
        }
        return result
    }

    /// Blend：2つのプレイリストを交互に混ぜた新しいプレイリストを作る。
    /// 重複曲は1回だけ入れる。
    @MainActor
    @discardableResult
    static func blend(_ a: Playlist, _ b: Playlist,
                      library: LibraryStore) -> Playlist {
        let listA = a.trackIDs
        let listB = b.trackIDs
        var merged: [UUID] = []
        var seen = Set<UUID>()
        var index = 0
        while index < listA.count || index < listB.count {
            if index < listA.count, seen.insert(listA[index]).inserted {
                merged.append(listA[index])
            }
            if index < listB.count, seen.insert(listB[index]).inserted {
                merged.append(listB[index])
            }
            index += 1
        }
        let playlist = library.createPlaylist(name: "Blend：\(a.name) × \(b.name)")
        if let i = library.playlists.firstIndex(where: { $0.id == playlist.id }) {
            library.playlists[i].trackIDs = merged
            library.save()
        }
        return playlist
    }
}
