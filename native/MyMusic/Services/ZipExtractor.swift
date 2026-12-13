import Foundation
import Compression

/// 外部ライブラリなしのZIP展開（stored / deflate、ZIP64対応）。
/// 中央ディレクトリを読んで各エントリをストリーミングinflateし、
/// 大きなモデル（数百MB）でもメモリに全展開しない。
enum ZipExtractor {
    enum ZipError: LocalizedError {
        case invalidArchive(String)
        case unsupportedMethod(entry: String, method: Int)
        case inflateFailed(entry: String, reason: String)
        var errorDescription: String? {
            switch self {
            case .invalidArchive(let reason):
                return "ZIPファイルとして読み取れませんでした（\(reason)）"
            case .unsupportedMethod(let entry, let method):
                return "未対応のZIP圧縮方式です（\(entry): 方式\(method)）"
            case .inflateFailed(let entry, let reason):
                return "ZIPの展開に失敗しました（\(entry): \(reason)）"
            }
        }
    }

    private struct Entry {
        let name: String
        let method: Int
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    /// zipURL を destination ディレクトリへ展開する
    static func extract(zipURL: URL, to destination: URL) throws {
        let data = try Data(contentsOf: zipURL, options: .mappedIfSafe)
        let entries = try parseCentralDirectory(data)
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        for entry in entries {
            // パストラバーサル防止
            let safeName = entry.name
                .split(separator: "/")
                .filter { $0 != ".." && $0 != "." }
                .joined(separator: "/")
            if safeName.isEmpty { continue }
            let outURL = destination.appendingPathComponent(safeName)
            if entry.name.hasSuffix("/") {
                try fm.createDirectory(at: outURL, withIntermediateDirectories: true)
                continue
            }
            try fm.createDirectory(at: outURL.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            let payload = try payloadRange(data: data, entry: entry)
            // 前回の部分展開が残っていても切り詰めて書き直す
            if fm.fileExists(atPath: outURL.path) {
                try fm.removeItem(at: outURL)
            }
            guard fm.createFile(atPath: outURL.path, contents: nil) else {
                throw ZipError.inflateFailed(entry: entry.name,
                                             reason: "出力ファイルを作成できませんでした")
            }
            let handle = try FileHandle(forWritingTo: outURL)
            do {
                switch entry.method {
                case 0: // stored
                    var offset = payload.lowerBound
                    while offset < payload.upperBound {
                        let end = min(offset + 1_048_576, payload.upperBound)
                        try handle.write(contentsOf: data.subdata(in: offset..<end))
                        offset = end
                    }
                    if payload.count != entry.uncompressedSize {
                        throw ZipError.inflateFailed(
                            entry: entry.name,
                            reason: "サイズ不一致（\(payload.count) / \(entry.uncompressedSize)バイト）")
                    }
                case 8: // deflate（生deflate。COMPRESSION_ZLIBはラッパなし形式）
                    try inflate(data: data, range: payload,
                                expectedSize: entry.uncompressedSize,
                                entryName: entry.name, to: handle)
                default:
                    throw ZipError.unsupportedMethod(entry: entry.name,
                                                     method: entry.method)
                }
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
        }
    }

    private static func parseCentralDirectory(_ data: Data) throws -> [Entry] {
        // EOCD（End of Central Directory）を末尾から探す
        let minSize = 22
        guard data.count >= minSize else {
            throw ZipError.invalidArchive("ファイルが小さすぎます（\(data.count)バイト）")
        }
        var eocdOffset: Int? = nil
        let searchStart = max(0, data.count - minSize - 65_536)
        var i = data.count - minSize
        while i >= searchStart {
            if readUInt32(data, i) == 0x0605_4b50 {
                eocdOffset = i
                break
            }
            i -= 1
        }
        guard let eocd = eocdOffset else {
            throw ZipError.invalidArchive("中央ディレクトリが見つかりません（ダウンロードが途中で切れている可能性）")
        }
        var count = Int(readUInt16(data, eocd + 10))
        var cdSize = Int(readUInt32(data, eocd + 12))
        var offset = Int(readUInt32(data, eocd + 16))

        // ZIP64: 値がセンチネル（0xFFFF / 0xFFFFFFFF）の場合は
        // EOCDの直前にあるZIP64 EOCDロケータ→ZIP64 EOCDから実値を読む
        if count == 0xFFFF || cdSize == 0xFFFF_FFFF || offset == 0xFFFF_FFFF {
            let locator = eocd - 20
            guard locator >= 0, readUInt32(data, locator) == 0x0706_4b50 else {
                throw ZipError.invalidArchive("ZIP64ロケータが見つかりません")
            }
            let zip64EOCD = Int(readUInt64(data, locator + 8))
            guard zip64EOCD + 56 <= data.count,
                  readUInt32(data, zip64EOCD) == 0x0606_4b50 else {
                throw ZipError.invalidArchive("ZIP64中央ディレクトリが読み取れません")
            }
            count = Int(readUInt64(data, zip64EOCD + 32))
            cdSize = Int(readUInt64(data, zip64EOCD + 40))
            offset = Int(readUInt64(data, zip64EOCD + 48))
        }
        _ = cdSize

        var entries: [Entry] = []
        for index in 0..<count {
            guard offset + 46 <= data.count,
                  readUInt32(data, offset) == 0x0201_4b50 else {
                throw ZipError.invalidArchive("エントリ\(index)の中央ディレクトリが壊れています")
            }
            let method = Int(readUInt16(data, offset + 10))
            var compressed = Int(readUInt32(data, offset + 20))
            var uncompressed = Int(readUInt32(data, offset + 24))
            let nameLength = Int(readUInt16(data, offset + 28))
            let extraLength = Int(readUInt16(data, offset + 30))
            let commentLength = Int(readUInt16(data, offset + 32))
            var localOffset = Int(readUInt32(data, offset + 42))
            let nameStart = offset + 46
            guard nameStart + nameLength + extraLength <= data.count else {
                throw ZipError.invalidArchive("エントリ\(index)がファイル末尾を超えています")
            }
            let nameData = data.subdata(in: nameStart..<nameStart + nameLength)
            let name = String(data: nameData, encoding: .utf8) ?? ""

            // ZIP64拡張フィールド（0x0001）: センチネルになっている項目だけ
            // 展開後サイズ→圧縮サイズ→ローカルヘッダ位置 の順に8バイトずつ入る
            if uncompressed == 0xFFFF_FFFF || compressed == 0xFFFF_FFFF
                || localOffset == 0xFFFF_FFFF {
                var p = nameStart + nameLength
                let extraEnd = p + extraLength
                while p + 4 <= extraEnd {
                    let fieldID = readUInt16(data, p)
                    let fieldSize = Int(readUInt16(data, p + 2))
                    if fieldID == 0x0001 {
                        var q = p + 4
                        if uncompressed == 0xFFFF_FFFF, q + 8 <= extraEnd {
                            uncompressed = Int(readUInt64(data, q)); q += 8
                        }
                        if compressed == 0xFFFF_FFFF, q + 8 <= extraEnd {
                            compressed = Int(readUInt64(data, q)); q += 8
                        }
                        if localOffset == 0xFFFF_FFFF, q + 8 <= extraEnd {
                            localOffset = Int(readUInt64(data, q)); q += 8
                        }
                    }
                    p += 4 + fieldSize
                }
            }

            entries.append(Entry(name: name, method: method,
                                 compressedSize: compressed,
                                 uncompressedSize: uncompressed,
                                 localHeaderOffset: localOffset))
            offset = nameStart + nameLength + extraLength + commentLength
        }
        return entries
    }

    private static func payloadRange(data: Data, entry: Entry) throws -> Range<Int> {
        let offset = entry.localHeaderOffset
        guard offset + 30 <= data.count,
              readUInt32(data, offset) == 0x0403_4b50 else {
            throw ZipError.invalidArchive("\(entry.name)のローカルヘッダが壊れています")
        }
        let nameLength = Int(readUInt16(data, offset + 26))
        let extraLength = Int(readUInt16(data, offset + 28))
        let start = offset + 30 + nameLength + extraLength
        let end = start + entry.compressedSize
        guard start <= data.count, end <= data.count else {
            throw ZipError.invalidArchive(
                "\(entry.name)がファイル末尾を超えています（ダウンロードが途中で切れている可能性）")
        }
        return start..<end
    }

    /// Compressionフレームワークで生deflateをチャンク展開。
    ///
    /// 重要: compression_stream_process は入力を全て消費するとは限らない
    /// （出力が埋まらなくても未消費の入力が残ることがある）。
    /// そのため入力は src_size が0になった時だけ次チャンクへ進める。
    /// 以前の実装は毎回次チャンクで上書きして未消費入力を捨てていたため、
    /// 大きなエントリ（weight.bin 582MB）でストリームが壊れて失敗していた。
    private static func inflate(data: Data, range: Range<Int>,
                                expectedSize: Int, entryName: String,
                                to handle: FileHandle) throws {
        if range.isEmpty {
            if expectedSize == 0 { return }
            throw ZipError.inflateFailed(entry: entryName,
                                         reason: "圧縮データが空です")
        }
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE,
                                      COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ZipError.inflateFailed(entry: entryName,
                                         reason: "デコーダを初期化できませんでした")
        }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = 1_048_576
        let outputBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { outputBuffer.deallocate() }

        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                throw ZipError.inflateFailed(entry: entryName,
                                             reason: "入力データを読み取れませんでした")
            }
            var nextInput = range.lowerBound
            var finalChunkLoaded = false
            var totalProduced = 0
            var stallCount = 0
            var status = COMPRESSION_STATUS_OK
            stream.src_size = 0

            repeat {
                // 入力は消費し切った時だけ次チャンクを渡す（未消費分を捨てない）
                if stream.src_size == 0, nextInput < range.upperBound {
                    let end = min(nextInput + chunkSize, range.upperBound)
                    stream.src_ptr = base + nextInput
                    stream.src_size = end - nextInput
                    finalChunkLoaded = end >= range.upperBound
                    nextInput = end
                }
                let srcBefore = stream.src_size
                stream.dst_ptr = outputBuffer
                stream.dst_size = chunkSize
                status = compression_stream_process(
                    &stream,
                    finalChunkLoaded
                        ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    try handle.write(contentsOf: Data(bytes: outputBuffer,
                                                      count: produced))
                    totalProduced += produced
                }
                if status == COMPRESSION_STATUS_ERROR {
                    throw ZipError.inflateFailed(
                        entry: entryName,
                        reason: "deflate展開エラー（展開済み\(totalProduced) / \(expectedSize)バイト）")
                }
                // 進捗が全くない状態が続く場合は無限ループ防止で打ち切る
                if produced == 0, stream.src_size == srcBefore,
                   status == COMPRESSION_STATUS_OK {
                    stallCount += 1
                    if stallCount > 8 {
                        throw ZipError.inflateFailed(
                            entry: entryName,
                            reason: "展開が進みませんでした（展開済み\(totalProduced) / \(expectedSize)バイト）")
                    }
                } else {
                    stallCount = 0
                }
            } while status == COMPRESSION_STATUS_OK

            guard status == COMPRESSION_STATUS_END else {
                throw ZipError.inflateFailed(
                    entry: entryName,
                    reason: "展開が最後まで完了しませんでした（展開済み\(totalProduced) / \(expectedSize)バイト）")
            }
            guard totalProduced == expectedSize else {
                throw ZipError.inflateFailed(
                    entry: entryName,
                    reason: "サイズ不一致（展開済み\(totalProduced) / \(expectedSize)バイト）")
            }
        }
    }

    private static func readUInt16(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readUInt64(_ data: Data, _ offset: Int) -> UInt64 {
        UInt64(readUInt32(data, offset))
            | (UInt64(readUInt32(data, offset + 4)) << 32)
    }
}
