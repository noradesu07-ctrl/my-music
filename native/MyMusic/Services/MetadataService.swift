import Foundation

/// iTunes Search API による候補検索（キー不要）
struct MetadataCandidate: Identifiable, Hashable {
var id: Int { trackId}
let trackId: Int
let title: String
let artist: String
let album: String
let genre: String
let year: Int?
let trackNumber: Int?
let duration: Double
let artworkURL: URL? // 600x600
var previewURL: URL? = nil // 30秒試聴

var durationText: String {
let s = Int(duration)
return String(format: "%d:%02d", s / 60, s % 60)
}
}

enum MetadataService {
private static let cacheLock = NSLock()
private static var cache: [String: [MetadataCandidate]] = [:]
private struct Response: Decodable {
struct Item: Decodable {
let trackId: Int?
let trackName: String?
let artistName: String?
let collectionName: String?
let primaryGenreName: String?
let releaseDate: String?
let trackNumber: Int?
let trackTimeMillis: Int?
let artworkUrl100: String?
let previewUrl: String?
}
let results: [Item]
}

static func search(title: String, artist: String) async throws -> [MetadataCandidate] {
let term = "\(artist) \(title)".trimmingCharacters(in: .whitespaces)
cacheLock.lock(); let hit = cache[term]; cacheLock.unlock()
if let hit { return hit }
var comps = URLComponents(string: "https://itunes.apple.com/search")!
comps.queryItems = [
URLQueryItem(name: "term", value: term),
URLQueryItem(name: "media", value: "music"),
URLQueryItem(name: "entity", value: "song"),
URLQueryItem(name: "country", value: "JP"),
URLQueryItem(name: "limit", value: "25"),
URLQueryItem(name: "lang", value: "ja_jp"),
]
let (data, _) = try await URLSession.shared.data(from: comps.url!)
let decoded = try JSONDecoder().decode(Response.self, from: data)
let out = decoded.results.compactMap { item -> MetadataCandidate? in
guard let id = item.trackId, let name = item.trackName else { return nil}
let art = item.artworkUrl100.flatMap {
URL(string: $0.replacingOccurrences(of: "100x100", with: "600x600"))
}
let year = item.releaseDate.flatMap { Int($0.prefix(4))}
return MetadataCandidate(
trackId: id, title: name, artist: item.artistName ?? "",
album: item.collectionName ?? "", genre: item.primaryGenreName ?? "",
year: year, trackNumber: item.trackNumber,
duration: Double(item.trackTimeMillis ?? 0) / 1000.0,
artworkURL: art, previewURL: item.previewUrl.flatMap(URL.init(string:)))
}
cacheLock.lock(); if cache.count > 60 { cache.removeAll() }; cache[term] = out; cacheLock.unlock()
return out
}

/// 候補をスコアリングして最良を返す（タイトル一致・アーティスト一致・長さ近さ）
static func best(from candidates: [MetadataCandidate],
title: String, artist: String, duration: Double) -> MetadataCandidate? {
func norm(_ s: String) -> String {
s.lowercased().replacingOccurrences(of: " ", with: "")
.replacingOccurrences(of: "\u{3000}", with: "")
}
func score(_ c: MetadataCandidate) -> Double {
var s = 0.0
if norm(c.title) == norm(title) { s += 50}
else if norm(c.title).contains(norm(title)) || norm(title).contains(norm(c.title)) { s += 25}
if norm(c.artist) == norm(artist) { s += 30}
else if norm(c.artist).contains(norm(artist)) || norm(artist).contains(norm(c.artist)) { s += 15}
if duration > 0, c.duration > 0 {
s += max(0, 20 - abs(c.duration - duration))
}
return s
}
return candidates.max { a, b in score(a) < score(b)}
}

static func downloadArtwork(_ url: URL) async -> Data? {
guard let (data, response) = try? await URLSession.shared.data(from: url),
(response as? HTTPURLResponse)?.statusCode == 200 else { return nil}
return data
}

/// "Artist - Title" 形式のファイル名/動画タイトルから推測
static func guess(from raw: String) -> (artist: String, title: String) {
var s = raw
for junk in ["", "[Official Music Video]", "(Official Music Video)",
"", "[MV]", "(MV)", "Official Audio", "", " - YouTube"] {
s = s.replacingOccurrences(of: junk, with: "")
}
s = s.trimmingCharacters(in: .whitespaces)
for sep in [" - ", " – ", " / ", "「"] {
if let range = s.range(of: sep) {
let left = String(s[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
var right = String(s[range.upperBound...]).trimmingCharacters(in: .whitespaces)
right = right.replacingOccurrences(of: "」", with: "")
if !left.isEmpty, !right.isEmpty { return (left, right) }
}
}
return ("", s)
}
}

// MARK: - アルバム一覧・チャート（フェーズ2）
struct AlbumInfo: Identifiable, Hashable {
    var id: String { artist + "\u{1}" + name }
    let name: String
    let artist: String
    let year: Int?
    let releaseDate: Date?
    let artworkURL: URL?
    let trackCount: Int?
}

struct ChartSong: Identifiable, Hashable {
    var id: String { title + "\u{1}" + artist }
    let rank: Int
    let title: String
    let artist: String
    let artworkURL: URL?
}

extension MetadataService {
    private struct AlbumResponse: Decodable {
        struct Item: Decodable {
            let collectionName: String?
            let artistName: String?
            let releaseDate: String?
            let artworkUrl100: String?
            let trackCount: Int?
        }
        let results: [Item]
    }

    /// アーティストのアルバム一覧（iTunes JP、新しい順）。
    /// 新着検出とアーティストページのディスコグラフィー用。
    static func albums(forArtist artist: String) async -> [AlbumInfo] {
        let name = artist.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return [] }
        var comps = URLComponents(string: "https://itunes.apple.com/search")!
        comps.queryItems = [
            URLQueryItem(name: "term", value: name),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "album"),
            URLQueryItem(name: "country", value: "JP"),
            URLQueryItem(name: "limit", value: "50"),
            URLQueryItem(name: "lang", value: "ja_jp"),
        ]
        guard let url = comps.url,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let decoded = try? JSONDecoder().decode(AlbumResponse.self, from: data)
        else { return [] }
        let formatter = ISO8601DateFormatter()
        var seen = Set<String>()
        let albums = decoded.results.compactMap { item -> AlbumInfo? in
            guard let album = item.collectionName, !album.isEmpty,
                  let itemArtist = item.artistName,
                  itemArtist.localizedCaseInsensitiveContains(name)
                    || name.localizedCaseInsensitiveContains(itemArtist)
            else { return nil }
            guard seen.insert(album.lowercased()).inserted else { return nil }
            let date = item.releaseDate.flatMap { formatter.date(from: $0) }
            let art = item.artworkUrl100.flatMap {
                URL(string: $0.replacingOccurrences(of: "100x100", with: "600x600"))
            }
            return AlbumInfo(name: album, artist: itemArtist,
                             year: item.releaseDate.flatMap { Int($0.prefix(4)) },
                             releaseDate: date, artworkURL: art,
                             trackCount: item.trackCount)
        }
        return albums.sorted {
            ($0.releaseDate ?? .distantPast) > ($1.releaseDate ?? .distantPast)
        }
    }

    /// アルバム収録曲（iTunes JP検索からアルバム名一致を抽出、曲順）
    static func albumTracks(artist: String, album: String) async -> [MetadataCandidate] {
        let candidates = (try? await search(title: album, artist: artist)) ?? []
        let matched = candidates.filter {
            $0.album.localizedCaseInsensitiveCompare(album) == .orderedSame
                || $0.album.localizedCaseInsensitiveContains(album)
        }
        let base = matched.isEmpty ? candidates : matched
        return base.sorted { ($0.trackNumber ?? 999) < ($1.trackNumber ?? 999) }
    }

    /// 日本のトップソング（iTunes RSS）。失敗時は空（表示側で隠す）
    static func topSongsJP(limit: Int = 20) async -> [ChartSong] {
        let urlString = "https://itunes.apple.com/jp/rss/topsongs/limit=\(limit)/json"
        guard let url = URL(string: urlString),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let feed = json["feed"] as? [String: Any],
              let entries = feed["entry"] as? [[String: Any]]
        else { return [] }
        return entries.enumerated().compactMap { index, entry in
            let title = (entry["im:name"] as? [String: Any])?["label"] as? String
            let artist = (entry["im:artist"] as? [String: Any])?["label"] as? String
            guard let title, let artist else { return nil }
            var art: URL? = nil
            if let images = entry["im:image"] as? [[String: Any]],
               let label = images.last?["label"] as? String {
                art = URL(string: label.replacingOccurrences(
                    of: "170x170", with: "300x300"))
            }
            return ChartSong(rank: index + 1, title: title, artist: artist,
                             artworkURL: art)
        }
    }
}
