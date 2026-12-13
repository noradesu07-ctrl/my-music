import Foundation

/// MP3へのID3v2.3書き込み（TIT2/TPE1/TALB/TYER/TRCK/TCON/APIC/USLT/SYLT）
/// 既存ID3v2タグを置換し、音声データ本体はそのまま保持する。
enum TagWriter {
    static func writeMP3Tags(to fileURL: URL, track: Track, artworkData: Data?) throws {
        guard fileURL.pathExtension.lowercased() == "mp3" else { return }
        var data = try Data(contentsOf: fileURL)
        // 既存ID3v2を除去
        if data.count > 10, data[0] == 0x49, data[1] == 0x44, data[2] == 0x33 { // "ID3"
            let size = Int(data[6] & 0x7F) << 21 | Int(data[7] & 0x7F) << 14
                | Int(data[8] & 0x7F) << 7 | Int(data[9] & 0x7F)
            let total = 10 + size
            if total < data.count { data = data.subdata(in: total..<data.count) }
        }
        var frames = Data()
        frames += textFrame("TIT2", track.title)
        frames += textFrame("TPE1", track.artist)
        if !track.album.isEmpty { frames += textFrame("TALB", track.album) }
        if let year = track.year { frames += textFrame("TYER", String(year)) }
        if let n = track.trackNumber { frames += textFrame("TRCK", String(n)) }
        if !track.genre.isEmpty { frames += textFrame("TCON", track.genre) }
        if let artworkData { frames += apicFrame(artworkData) }
        let plain = track.plainLyrics.isEmpty
            ? track.lyrics.map(\.text).joined(separator: "\n") : track.plainLyrics
        if !plain.isEmpty { frames += usltFrame(plain) }
        if !track.lyrics.isEmpty { frames += syltFrame(track.adjustedLyrics) }

        var header = Data([0x49, 0x44, 0x33, 0x03, 0x00, 0x00]) // ID3 v2.3
        header += synchsafe(frames.count)
        try (header + frames + data).write(to: fileURL, options: .atomic)
    }

    /// 同名 .lrc サイドカー書き出し
    static func writeLRC(for track: Track, beside fileURL: URL) {
        guard !track.lyrics.isEmpty else { return }
        let lrcURL = fileURL.deletingPathExtension().appendingPathExtension("lrc")
        try? LyricsService.toLRC(track.adjustedLyrics)
            .write(to: lrcURL, atomically: true, encoding: .utf8)
    }

    // MARK: - フレーム生成
    private static func frame(_ id: String, _ payload: Data) -> Data {
        var out = Data(id.utf8)
        var size = UInt32(payload.count).bigEndian
        out.append(Data(bytes: &size, count: 4))
        out.append(Data([0x00, 0x00])) // flags
        out.append(payload)
        return out
    }

    /// UTF-16LE with BOM (encoding byte 0x01)
    private static func utf16(_ s: String) -> Data {
        var out = Data([0x01, 0xFF, 0xFE])
        if let d = s.data(using: .utf16LittleEndian) { out += d }
        return out
    }

    private static func textFrame(_ id: String, _ value: String) -> Data {
        frame(id, utf16(value))
    }

    private static func apicFrame(_ image: Data) -> Data {
        var payload = Data([0x00]) // encoding ISO-8859-1
        payload += Data("image/jpeg".utf8)
        payload.append(0x00)
        payload.append(0x03)       // picture type: cover front
        payload.append(0x00)       // description terminator
        payload += image
        return frame("APIC", payload)
    }

    private static func usltFrame(_ text: String) -> Data {
        var payload = Data([0x01])               // UTF-16
        payload += Data("jpn".utf8)              // language
        payload += Data([0xFF, 0xFE, 0x00, 0x00]) // empty description + terminator
        if let d = text.data(using: .utf16LittleEndian) { payload += d }
        return frame("USLT", payload)
    }

    private static func syltFrame(_ lines: [LyricLine]) -> Data {
        var payload = Data([0x01])               // UTF-16
        payload += Data("jpn".utf8)
        payload.append(0x02)                     // timestamp format: milliseconds
        payload.append(0x01)                     // content type: lyrics
        payload += Data([0xFF, 0xFE, 0x00, 0x00]) // empty description
        for line in lines {
            if let d = line.text.data(using: .utf16LittleEndian) { payload += d }
            payload += Data([0x00, 0x00])
            var ms = UInt32(max(0, line.time * 1000)).bigEndian
            payload.append(Data(bytes: &ms, count: 4))
        }
        return frame("SYLT", payload)
    }

    private static func synchsafe(_ size: Int) -> Data {
        Data([
            UInt8((size >> 21) & 0x7F), UInt8((size >> 14) & 0x7F),
            UInt8((size >> 7) & 0x7F), UInt8(size & 0x7F),
        ])
    }
}
