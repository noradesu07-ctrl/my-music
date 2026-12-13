import Foundation
import AVFoundation
import CoreMedia
import Copus

/// WebMコンテナのOpus音声（YouTube itag 251/774）を端末内でデコードし、
/// AAC 256kbpsのm4aへ変換する。解析・トリミング・タグ・ローカル再生は
/// 変換後のm4aで既存パイプラインをそのまま通す。
/// デコードは alta/swift-opus 同梱の libopus（BSD）を使う。
enum OpusImporter {
    private static func fail(_ message: String) -> NSError {
        NSError(domain: "MyMusic", code: 20,
                userInfo: [NSLocalizedDescriptionKey: message])
    }

    // MARK: - EBML / WebM デマルチプレクサ（最小実装）

    private struct Element {
        let id: UInt32
        let start: Int      // データ開始位置
        let end: Int        // データ終了位置（排他）
    }

    private struct Demuxed {
        var channels: Int = 2
        var preSkip: Int = 312
        var packets: [Data] = []
    }

    /// EBMLの可変長整数を読む。idMode=trueはID（先行ビット保持）、
    /// falseはサイズ（先行ビット除去、全ビット1は未知サイズで-1）
    private static func readVint(_ data: Data, at pos: Int, idMode: Bool)
        -> (value: UInt64, length: Int)? {
        guard pos < data.count else { return nil }
        let first = data[pos]
        guard first != 0 else { return nil }
        var length = 1
        var mask: UInt8 = 0x80
        while first & mask == 0 {
            length += 1
            mask >>= 1
            if length > 8 { return nil }
        }
        guard pos + length <= data.count else { return nil }
        var value: UInt64 = UInt64(idMode ? first : (first & ~mask))
        for i in 1..<length {
            value = (value << 8) | UInt64(data[pos + i])
        }
        if !idMode {
            let unknown = (UInt64(1) << UInt64(7 * length)) - 1
            if value == unknown { return (UInt64.max, length) }
        }
        return (value, length)
    }

    private static func readElement(_ data: Data, at pos: Int, limit: Int)
        -> (element: Element, next: Int)? {
        guard let (id, idLen) = readVint(data, at: pos, idMode: true),
              id <= UInt64(UInt32.max),
              let (size, sizeLen) = readVint(data, at: pos + idLen, idMode: false)
        else { return nil }
        let start = pos + idLen + sizeLen
        let end: Int
        if size == UInt64.max {
            end = limit
        } else {
            end = min(start + Int(size), limit)
        }
        guard start <= end else { return nil }
        return (Element(id: UInt32(id), start: start, end: end), end)
    }

    private static func uintValue(_ data: Data, _ element: Element) -> UInt64 {
        var value: UInt64 = 0
        for i in element.start..<element.end {
            value = (value << 8) | UInt64(data[i])
        }
        return value
    }

    /// SimpleBlock / Block の中身からOpusパケット列を取り出す（レーシング対応）
    private static func blockPackets(_ data: Data, _ element: Element,
                                     opusTrack: UInt64) -> [Data] {
        var pos = element.start
        guard let (track, trackLen) = readVint(data, at: pos, idMode: false) else {
            return []
        }
        pos += trackLen
        guard track == opusTrack, pos + 3 <= element.end else { return [] }
        pos += 2  // タイムコード
        let flags = data[pos]
        pos += 1
        let lacing = (flags >> 1) & 0x03
        if lacing == 0 {
            guard pos < element.end else { return [] }
            return [data.subdata(in: pos..<element.end)]
        }
        guard pos < element.end else { return [] }
        let count = Int(data[pos]) + 1
        pos += 1
        var sizes: [Int] = []
        switch lacing {
        case 1:  // Xiphレーシング
            for _ in 0..<(count - 1) {
                var size = 0
                while pos < element.end {
                    let byte = Int(data[pos])
                    pos += 1
                    size += byte
                    if byte < 255 { break }
                }
                sizes.append(size)
            }
        case 2:  // 固定サイズレーシング
            let total = element.end - pos
            guard count > 0, total % count == 0 else { return [] }
            sizes = Array(repeating: total / count, count: count - 1)
        default:  // EBMLレーシング
            guard let (first, len) = readVint(data, at: pos, idMode: false) else {
                return []
            }
            pos += len
            var previous = Int(first)
            sizes.append(previous)
            for _ in 1..<(count - 1) {
                guard let (raw, len) = readVint(data, at: pos, idMode: false) else {
                    return []
                }
                pos += len
                // 符号付き可変長整数として解釈
                let bits = 7 * len
                let bias = (1 << (bits - 1)) - 1
                let delta = Int(raw) - bias
                previous += delta
                guard previous >= 0 else { return [] }
                sizes.append(previous)
            }
        }
        var packets: [Data] = []
        for size in sizes {
            guard size >= 0, pos + size <= element.end else { return [] }
            packets.append(data.subdata(in: pos..<(pos + size)))
            pos += size
        }
        guard pos <= element.end else { return [] }
        if pos < element.end {
            packets.append(data.subdata(in: pos..<element.end))
        }
        return packets
    }

    private static func demux(_ data: Data) throws -> Demuxed {
        var result = Demuxed()
        var opusTrack: UInt64? = nil

        // まずTracksを探してOpusトラック番号とOpusHeadを読む。
        // 見つからなければトラック1を仮定する（YouTube音声のみWebMは単一トラック）。
        func scanTracks(from: Int, to: Int) {
            var pos = from
            while pos < to, let (element, next) = readElement(data, at: pos, limit: to) {
                switch element.id {
                case 0x18538067, 0x1654AE6B:  // Segment, Tracks
                    scanTracks(from: element.start, to: element.end)
                case 0xAE:  // TrackEntry
                    var trackNumber: UInt64? = nil
                    var codecID = ""
                    var codecPrivate: Data? = nil
                    var channels: Int? = nil
                    var inner = element.start
                    while inner < element.end,
                          let (child, childNext) = readElement(data, at: inner, limit: element.end) {
                        switch child.id {
                        case 0xD7:  // TrackNumber
                            trackNumber = uintValue(data, child)
                        case 0x86:  // CodecID
                            codecID = String(bytes: data[child.start..<child.end],
                                             encoding: .ascii) ?? ""
                        case 0x63A2:  // CodecPrivate（OpusHead）
                            codecPrivate = data.subdata(in: child.start..<child.end)
                        case 0xE1:  // Audio
                            var audioPos = child.start
                            while audioPos < child.end,
                                  let (audioChild, audioNext) = readElement(
                                    data, at: audioPos, limit: child.end) {
                                if audioChild.id == 0x9F {  // Channels
                                    channels = Int(uintValue(data, audioChild))
                                }
                                audioPos = audioNext
                            }
                        default:
                            break
                        }
                        inner = childNext
                    }
                    if codecID == "A_OPUS", let trackNumber {
                        opusTrack = trackNumber
                        if let channels, channels > 0 { result.channels = channels }
                        if let head = codecPrivate, head.count >= 12,
                           String(bytes: head[0..<8], encoding: .ascii) == "OpusHead" {
                            result.channels = Int(head[9])
                            result.preSkip = Int(head[10]) | (Int(head[11]) << 8)
                        }
                    }
                default:
                    break
                }
                pos = next
            }
        }
        scanTracks(from: 0, to: data.count)
        let track = opusTrack ?? 1

        // Cluster内のSimpleBlock / BlockGroup>Blockを順に集める
        func scanBlocks(from: Int, to: Int) {
            var pos = from
            while pos < to, let (element, next) = readElement(data, at: pos, limit: to) {
                switch element.id {
                case 0x18538067, 0x1F43B675, 0xA0:  // Segment, Cluster, BlockGroup
                    scanBlocks(from: element.start, to: element.end)
                case 0xA3, 0xA1:  // SimpleBlock, Block
                    result.packets.append(
                        contentsOf: blockPackets(data, element, opusTrack: track))
                default:
                    break
                }
                pos = next
            }
        }
        scanBlocks(from: 0, to: data.count)

        guard !result.packets.isEmpty else {
            throw fail("WebMからOpus音声を取り出せませんでした")
        }
        if result.channels < 1 || result.channels > 2 {
            // YouTube音声はモノラル/ステレオのみ。それ以外は安全側で失敗させる
            throw fail("対応していないチャンネル数です（\(result.channels)）")
        }
        return result
    }

    // MARK: - デコード → AAC 256kbps m4a

    /// WebM(Opus)をAAC 256kbpsのm4aへ変換する
    static func convertWebMOpusToM4A(source: URL, destination: URL) async throws {
        let data = try Data(contentsOf: source)
        let demuxed = try demux(data)
        let channels = demuxed.channels

        var error: Int32 = 0
        guard let decoder = opus_decoder_create(48000, Int32(channels), &error),
              error == 0 else {
            throw fail("Opusデコーダーを作れませんでした")
        }
        defer { opus_decoder_destroy(decoder) }

        try? FileManager.default.removeItem(at: destination)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .m4a)
        let writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: 256_000,
        ])
        writerInput.expectsMediaDataInRealTime = false
        writer.add(writerInput)
        guard writer.startWriting() else {
            throw writer.error ?? fail("変換を開始できませんでした")
        }
        writer.startSession(atSourceTime: .zero)

        // PCMフォーマット（48kHz 16bit インターリーブ）
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(2 * channels),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(2 * channels),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 16,
            mReserved: 0)
        var formatDescription: CMAudioFormatDescription?
        let formatStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDescription)
        guard formatStatus == noErr, let formatDescription else {
            writer.cancelWriting()
            throw fail("音声フォーマットを作れませんでした")
        }

        var pcm = Data()                 // 書き込み待ちPCM
        var totalFrames: Int64 = 0       // 書き込み済みフレーム数
        var skipRemaining = demuxed.preSkip
        var decodedPackets = 0
        let maxFramesPerPacket = 5760    // 120ms @48kHz
        var sampleBuffer = [Int16](repeating: 0, count: maxFramesPerPacket * channels)

        func flush(force: Bool) throws {
            let bytesPerFrame = 2 * channels
            let frames = pcm.count / bytesPerFrame
            guard frames > 0, force || frames >= 48000 else { return }
            let byteCount = frames * bytesPerFrame
            var blockBuffer: CMBlockBuffer?
            let blockStatus = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: byteCount,
                flags: 0,
                blockBufferOut: &blockBuffer)
            guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else {
                throw fail("音声バッファを作れませんでした")
            }
            let copyStatus = pcm.withUnsafeBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return -1 }
                return CMBlockBufferReplaceDataBytes(
                    with: base, blockBuffer: blockBuffer,
                    offsetIntoDestination: 0, dataLength: byteCount)
            }
            guard copyStatus == kCMBlockBufferNoErr else {
                throw fail("音声バッファへ書き込めませんでした")
            }
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 48000),
                presentationTimeStamp: CMTime(value: totalFrames, timescale: 48000),
                decodeTimeStamp: .invalid)
            var sample: CMSampleBuffer?
            let sampleStatus = CMSampleBufferCreate(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuffer,
                dataReady: true,
                makeDataReadyCallback: nil,
                refcon: nil,
                formatDescription: formatDescription,
                sampleCount: frames,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 0,
                sampleSizeArray: nil,
                sampleBufferOut: &sample)
            guard sampleStatus == noErr, let sample else {
                throw fail("音声サンプルを作れませんでした")
            }
            while !writerInput.isReadyForMoreMediaData {
                if writer.status == .failed {
                    throw writer.error ?? fail("変換に失敗しました")
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
            guard writerInput.append(sample) else {
                throw writer.error ?? fail("変換に失敗しました")
            }
            totalFrames += Int64(frames)
            pcm.removeFirst(byteCount)
        }

        do {
            for packet in demuxed.packets {
                let decoded: Int32 = packet.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return -1 }
                    return opus_decode(
                        decoder,
                        base.assumingMemoryBound(to: UInt8.self),
                        Int32(packet.count),
                        &sampleBuffer,
                        Int32(maxFramesPerPacket),
                        0)
                }
                guard decoded > 0 else { continue }
                decodedPackets += 1
                var frames = Int(decoded)
                var offset = 0
                if skipRemaining > 0 {
                    let skipped = min(skipRemaining, frames)
                    skipRemaining -= skipped
                    offset += skipped * channels
                    frames -= skipped
                }
                guard frames > 0 else { continue }
                sampleBuffer.withUnsafeBufferPointer { buffer in
                    guard let base = buffer.baseAddress else { return }
                    pcm.append(Data(bytes: base + offset,
                                    count: frames * channels * 2))
                }
                try flush(force: false)
            }
            try flush(force: true)
        } catch {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }

        guard decodedPackets > 0, totalFrames > 48000 else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            throw fail("Opus音声をデコードできませんでした")
        }
        writerInput.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: destination)
            throw writer.error ?? fail("変換に失敗しました")
        }
    }
}
