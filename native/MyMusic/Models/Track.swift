import Foundation
import SwiftUI

struct Track: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var title: String
    var artist: String
    var album: String = ""
    var genre: String = ""
    var year: Int? = nil
    var trackNumber: Int? = nil
    var fileName: String? = nil          // Documents内ファイル名。nilは未登録
    var artworkFileName: String? = nil   // Documents/Artwork内ファイル名
    var duration: Double = 0
    var lyrics: [LyricLine] = []
    var plainLyrics: String = ""
    var lyricOffset: Double = 0          // 手動タイミング補正（秒、正で遅らせる）
    var liked: Bool = false
    var playCount: Int = 0
    var lastPlayedAt: Date? = nil
    var addedAt: Date = Date()
    var sourceURL: String? = nil         // YouTube等の取り込み元
    var hue: Double = 0.6                // ジャケット無い時の色相
    var streamVideoID: String? = nil     // YouTube Musicストリーミング用（ライブラリ未登録）
    var streamURLString: String? = nil   // iTunes試聴等の直接URL
    var artworkURLString: String? = nil  // オンラインジャケットURL
    var qobuzTrackID: String? = nil      // Qobuzロスレス用
    var itunesTrackID: Int? = nil        // iTunes JP検索候補（タグ持ち回し用）
    var loudnessLUFS: Double? = nil      // 曲のラウドネス（音量統一用、YTM取り込み時に保存）
    var isStreaming: Bool { streamVideoID != nil || streamURLString != nil || qobuzTrackID != nil }
    var sourceLabel: String {
        if qobuzTrackID != nil { return "Qobuzロスレス" }
        if streamVideoID != nil { return "YouTube Music" }
        if streamURLString != nil { return "iTunes試聴（30秒）" }
        return "ライブラリ"
    }

    var color: Color { Color(hue: hue, saturation: 0.55, brightness: 0.75) }
    var durationText: String {
        let s = Int(duration)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
    /// オフセット適用済み歌詞
    var adjustedLyrics: [LyricLine] {
        lyrics.map { LyricLine(id: $0.id, time: max(0, $0.time + lyricOffset), text: $0.text) }
    }

    enum CodingKeys: String, CodingKey {
        case id, title, artist, album, genre, year, trackNumber, fileName, artworkFileName
        case duration, lyrics, plainLyrics, lyricOffset, liked, playCount, lastPlayedAt
        case addedAt, sourceURL, hue, streamVideoID, streamURLString, artworkURLString, qobuzTrackID, itunesTrackID, loudnessLUFS
    }

    init(id: UUID = UUID(), title: String, artist: String, album: String = "",
         genre: String = "", year: Int? = nil, trackNumber: Int? = nil,
         fileName: String? = nil, artworkFileName: String? = nil, duration: Double = 0,
         lyrics: [LyricLine] = [], plainLyrics: String = "", lyricOffset: Double = 0,
         liked: Bool = false, playCount: Int = 0, lastPlayedAt: Date? = nil,
         addedAt: Date = Date(), sourceURL: String? = nil, hue: Double = 0.6,
         loudnessLUFS: Double? = nil) {
        self.id = id; self.title = title; self.artist = artist; self.album = album
        self.genre = genre; self.year = year; self.trackNumber = trackNumber
        self.fileName = fileName; self.artworkFileName = artworkFileName
        self.duration = duration; self.lyrics = lyrics; self.plainLyrics = plainLyrics
        self.lyricOffset = lyricOffset; self.liked = liked; self.playCount = playCount
        self.lastPlayedAt = lastPlayedAt; self.addedAt = addedAt
        self.sourceURL = sourceURL; self.hue = hue; self.loudnessLUFS = loudnessLUFS
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        artist = try c.decodeIfPresent(String.self, forKey: .artist) ?? ""
        album = try c.decodeIfPresent(String.self, forKey: .album) ?? ""
        genre = try c.decodeIfPresent(String.self, forKey: .genre) ?? ""
        year = try c.decodeIfPresent(Int.self, forKey: .year)
        trackNumber = try c.decodeIfPresent(Int.self, forKey: .trackNumber)
        fileName = try c.decodeIfPresent(String.self, forKey: .fileName)
        artworkFileName = try c.decodeIfPresent(String.self, forKey: .artworkFileName)
        duration = try c.decodeIfPresent(Double.self, forKey: .duration) ?? 0
        lyrics = try c.decodeIfPresent([LyricLine].self, forKey: .lyrics) ?? []
        plainLyrics = try c.decodeIfPresent(String.self, forKey: .plainLyrics) ?? ""
        lyricOffset = try c.decodeIfPresent(Double.self, forKey: .lyricOffset) ?? 0
        liked = try c.decodeIfPresent(Bool.self, forKey: .liked) ?? false
        playCount = try c.decodeIfPresent(Int.self, forKey: .playCount) ?? 0
        lastPlayedAt = try c.decodeIfPresent(Date.self, forKey: .lastPlayedAt)
        addedAt = try c.decodeIfPresent(Date.self, forKey: .addedAt) ?? Date()
        sourceURL = try c.decodeIfPresent(String.self, forKey: .sourceURL)
        hue = try c.decodeIfPresent(Double.self, forKey: .hue) ?? 0.6
        streamVideoID = try c.decodeIfPresent(String.self, forKey: .streamVideoID)
        streamURLString = try c.decodeIfPresent(String.self, forKey: .streamURLString)
        artworkURLString = try c.decodeIfPresent(String.self, forKey: .artworkURLString)
        qobuzTrackID = try c.decodeIfPresent(String.self, forKey: .qobuzTrackID)
        itunesTrackID = try c.decodeIfPresent(Int.self, forKey: .itunesTrackID)
        loudnessLUFS = try c.decodeIfPresent(Double.self, forKey: .loudnessLUFS)
    }
}

struct LyricLine: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var time: Double
    var text: String
}

struct Playlist: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var trackIDs: [UUID] = []
    var createdAt: Date = Date()
}

