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

var durationText: String {
let s = Int(duration)
return String(format: "%d:%02d", s / 60, s % 60)
}
}

enum MetadataService {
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
}
let results: [Item]
}

static func search(title: String, artist: String) async throws -> [MetadataCandidate] {
let term = "\(artist) \(title)".trimmingCharacters(in:.whitespaces)
var comps = URLComponents(string: "https://itunes.apple.com/search")!
comps.queryItems = [
URLQueryItem(name: "term", value: term),
URLQueryItem(name: "media", value: "music"),
URLQueryItem(name: "entity", value: "song"),
URLQueryItem(name: "country", value: "JP"),
URLQueryItem(name: "limit", value: "20"),
]
let (data, _) = try await URLSession.shared.data(from: comps.url!)
let decoded = try JSONDecoder().decode(Response.self, from: data)
return decoded.results.compactMap { item in
guard let id = item.trackId, let name = item.trackName else { return nil}
let art = item.artworkUrl100.map {
URL(string: $0.replacingOccurrences(of: "100x100", with: "600x600"))
}?? nil
let year = item.releaseDate.flatMap { Int($0.prefix(4))}
return MetadataCandidate(
trackId: id, title: name, artist: item.artistName?? "",
album: item.collectionName?? "", genre: item.primaryGenreName?? "",
year: year, trackNumber: item.trackNumber,
duration: Double(item.trackTimeMillis?? 0) / 1000.0,
artworkURL: art?? nil)
}
}

/// 候補をスコアリングして最良を返す（タイトル一致・アーティスト一致・長さ近さ）
static func best(from candidates: [MetadataCandidate],
title: String, artist: String, duration: Double) -> MetadataCandidate? {
func norm(_ s: String) -> String {
s.lowercased().replacingOccurrences(of: " ", with: "")
.replacingOccurrences(of: "　", with: "")
}
return candidates.max { a, b in
score(a) < score(b)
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
s = s.trimmingCharacters(in:.whitespaces)
for sep in [" - ", " – ", " / ", "「"] {
if let range = s.range(of: sep) {
let left = String(s[..<range.lowerBound]).trimmingCharacters(in:.whitespaces)
var right = String(s[range.upperBound...]).trimmingCharacters(in:.whitespaces)
right = right.replacingOccurrences(of: "」", with: "")
if!left.isEmpty,!right.isEmpty { return (left, right)}
}
}
return ("", s)
}
}    static func best(from candidates: [MetadataCandidate],
                     title: String, artist: String, duration: Double) -> MetadataCandidate? {
        func norm(_ s: String) -> String {
            s.lowercased().replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "\u{3000}", with: "")
        }
        func score(_ c: MetadataCandidate) -> Double {
            var s = 0.0
            if norm(c.title) == norm(title) { s += 50 }
            else if norm(c.title).contains(norm(title)) || norm(title).contains(norm(c.title)) { s += 25 }
            if norm(c.artist) == norm(artist) { s += 30 }
            else if norm(c.artist).contains(norm(artist)) || norm(artist).contains(norm(c.artist)) { s += 15 }
            if duration > 0, c.duration > 0 {
                s += max(0, 20 - abs(c.duration - duration))
            }
            return s
        }
        return candidates.max { a, b in score(a) < score(b) }
    }


