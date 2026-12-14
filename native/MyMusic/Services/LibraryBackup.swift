import Foundation

/// ライブラリ全体（曲ファイル・ジャケット・library.json・playlists.json）を
/// 1つのzipに書き出し／読み戻しする。SideStore再インストールで消えても復元できる。
enum LibraryBackup {
    static var lastBackupKey: String { "lastLibraryBackupAt" }

    @MainActor
    static func export(library: LibraryStore) throws -> URL {
        let fm = FileManager.default
        let docs = library.documentsURL
        var entries: [(name: String, url: URL)] = []
        for name in ["library.json", "playlists.json"] {
            let url = docs.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) { entries.append((name, url)) }
        }
        for track in library.tracks {
            if let file = track.fileName {
                let url = docs.appendingPathComponent(file)
                if fm.fileExists(atPath: url.path) { entries.append((file, url)) }
                let lrc = url.deletingPathExtension().appendingPathExtension("lrc")
                if fm.fileExists(atPath: lrc.path) {
                    entries.append((lrc.lastPathComponent, lrc))
                }
            }
            if let art = track.artworkFileName {
                let url = library.artworkDirectory.appendingPathComponent(art)
                if fm.fileExists(atPath: url.path) {
                    entries.append(("Artwork/\(art)", url))
                }
            }
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let dest = fm.temporaryDirectory
            .appendingPathComponent("MyMusic-backup-\(formatter.string(from: Date())).zip")
        try? fm.removeItem(at: dest)
        try writeZip(entries: entries, to: dest)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastBackupKey)
        return dest
    }

    @MainActor
    static func restore(from zipURL: URL, library: LibraryStore) throws -> Int {
        let scoped = zipURL.startAccessingSecurityScopedResource()
        defer { if scoped { zipURL.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("mymusic-restore", isDirectory: true)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        try ZipExtractor.extract(zipURL: zipURL, to: staging)
        guard fm.fileExists(atPath: staging.appendingPathComponent("library.json").path) else {
            throw NSError(domain: "MyMusic", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "バックアップファイルとして読み取れませんでした"])
        }
        // 展開した全ファイルをDocumentsへ（Artwork含む）
        let docs = library.documentsURL
        var count = 0
        if let enumerator = fm.enumerator(at: staging, includingPropertiesForKeys: nil) {
            for case let file as URL in enumerator {
                var isDir: ObjCBool = false
                fm.fileExists(atPath: file.path, isDirectory: &isDir)
                if isDir.boolValue { continue }
                let relative = file.path.replacingOccurrences(of: staging.path + "/", with: "")
                let dest = docs.appendingPathComponent(relative)
                try fm.createDirectory(at: dest.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                try? fm.removeItem(at: dest)
                try fm.copyItem(at: file, to: dest)
                count += 1
            }
        }
        library.load()
        return library.tracks.count
    }

    // MARK: - ZIP書き出し（無圧縮stored。音声は元々圧縮済みなのでこれで十分）
    private static func writeZip(entries: [(name: String, url: URL)], to dest: URL) throws {
        var out = Data()
        var central = Data()
        for entry in entries {
            let data = try Data(contentsOf: entry.url)
            let nameData = Data(entry.name.utf8)
            let crc = crc32(data)
            let offset = UInt32(out.count)
            func u16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
            func u32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
            out += u32(0x04034b50) + u16(20) + u16(0x0800) + u16(0) + u16(0) + u16(0)
            out += u32(crc) + u32(UInt32(data.count)) + u32(UInt32(data.count))
            out += u16(UInt16(nameData.count)) + u16(0) + nameData + data
            central += u32(0x02014b50) + u16(20) + u16(20) + u16(0x0800) + u16(0)
            central += u16(0) + u16(0) + u32(crc) + u32(UInt32(data.count))
            central += u32(UInt32(data.count)) + u16(UInt16(nameData.count))
            central += u16(0) + u16(0) + u16(0) + u16(0) + u32(0) + u32(offset) + nameData
        }
        let centralOffset = UInt32(out.count)
        out += central
        func u16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        func u32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        out += u32(0x06054b50) + u16(0) + u16(0)
        out += u16(UInt16(entries.count)) + u16(UInt16(entries.count))
        out += u32(UInt32(central.count)) + u32(centralOffset) + u16(0)
        try out.write(to: dest)
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
