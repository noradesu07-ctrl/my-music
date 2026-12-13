import Foundation
import Compression

/// 外部ライブラリなしのZIP展開（stored / deflate）。
/// 中央ディレクトリを読んで各エントリをストリーミングinflateし、
/// 大きなモデル（数百MB）でもメモリに全展開しない。
enum ZipExtractor {
    enum ZipError: LocalizedError {
        case invalidArchive
        case unsupportedMethod(Int)
        case inflateFailed
        var errorDescription: String? {
            switch self {
            case .invalidArchive: return "ZIPファイルとして読み取れませんでした"
            case .unsupportedMethod(let m): return "未対応のZIP圧縮方式です（\(m)）"
            case .inflateFailed: return "ZIPの展開に失敗しました"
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
            try fm.createFile(atPath: outURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: outURL)
            defer { try? handle.close() }
            switch entry.method {
            case 0: // stored
                var offset = payload.lowerBound
                while offset < payload.upperBound {
                    let end = min(offset + 1_048_576, payload.upperBound)
                    try handle.write(contentsOf: data.subdata(in: offset..<end))
                    offset = end
                }
            case 8: // deflate
                try inflate(data: data, range: payload, to: handle)
            default:
                throw ZipError.unsupportedMethod(entry.method)
            }
        }
    }

    private static func parseCentralDirectory(_ data: Data) throws -> [Entry] {
        // EOCD（End of Central Directory）を末尾から探す
        let minSize = 22
        guard data.count >= minSize else { throw ZipError.invalidArchive }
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
        guard let eocd = eocdOffset else { throw ZipError.invalidArchive }
        let count = Int(readUInt16(data, eocd + 10))
        var offset = Int(readUInt32(data, eocd + 16))
        var entries: [Entry] = []
        for _ in 0..<count {
            guard offset + 46 <= data.count,
                  readUInt32(data, offset) == 0x0201_4b50 else {
                throw ZipError.invalidArchive
            }
            let method = Int(readUInt16(data, offset + 10))
            let compressed = Int(readUInt32(data, offset + 20))
            let uncompressed = Int(readUInt32(data, offset + 24))
            let nameLength = Int(readUInt16(data, offset + 28))
            let extraLength = Int(readUInt16(data, offset + 30))
            let commentLength = Int(readUInt16(data, offset + 32))
            let localOffset = Int(readUInt32(data, offset + 42))
            let nameStart = offset + 46
            let nameData = data.subdata(in: nameStart..<min(nameStart + nameLength, data.count))
            let name = String(data: nameData, encoding: .utf8) ?? ""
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
            throw ZipError.invalidArchive
        }
        let nameLength = Int(readUInt16(data, offset + 26))
        let extraLength = Int(readUInt16(data, offset + 28))
        let start = offset + 30 + nameLength + extraLength
        let end = min(start + entry.compressedSize, data.count)
        guard start <= end else { throw ZipError.invalidArchive }
        return start..<end
    }

    /// Compressionフレームワークで生deflateをチャンク展開
    private static func inflate(data: Data, range: Range<Int>,
                                to handle: FileHandle) throws {
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE,
                                      COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ZipError.inflateFailed
        }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = 1_048_576
        var inputOffset = range.lowerBound
        var outputBuffer = [UInt8](repeating: 0, count: chunkSize)
        var status = COMPRESSION_STATUS_OK
        repeat {
            let inputEnd = min(inputOffset + chunkSize, range.upperBound)
            let inputChunk = [UInt8](data.subdata(in: inputOffset..<inputEnd))
            let isLast = inputEnd >= range.upperBound
            inputOffset = inputEnd
            try inputChunk.withUnsafeBufferPointer { inPtr in
                stream.src_ptr = inPtr.baseAddress ?? UnsafePointer<UInt8>(bitPattern: 1)!
                stream.src_size = inputChunk.count
                repeat {
                    let produced: Int = try outputBuffer.withUnsafeMutableBufferPointer { outPtr in
                        stream.dst_ptr = outPtr.baseAddress!
                        stream.dst_size = chunkSize
                        status = compression_stream_process(
                            &stream,
                            isLast ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                        if status == COMPRESSION_STATUS_ERROR {
                            throw ZipError.inflateFailed
                        }
                        return chunkSize - stream.dst_size
                    }
                    if produced > 0 {
                        try handle.write(contentsOf: Data(outputBuffer.prefix(produced)))
                    }
                } while stream.dst_size == 0 && status == COMPRESSION_STATUS_OK
            }
        } while status == COMPRESSION_STATUS_OK && inputOffset < range.upperBound
        if status != COMPRESSION_STATUS_END && range.count > 0 {
            // 末尾まで読んでもENDにならない場合は破損として扱う
            if inputOffset >= range.upperBound && status != COMPRESSION_STATUS_END {
                throw ZipError.inflateFailed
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
}
