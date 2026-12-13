import Foundation
import AVFoundation

/// 音質をなるべく落とさず軽くする：AAC 256kbpsへ変換。
/// WAVは大幅削減、MP3 320kbpsも約2割削減。タグ・ジャケット・歌詞は保持する。
enum AudioCompressor {
    static let bitRate = 256_000

    // 設定（デフォルト：取り込み時自動変換ON、元ファイル保持OFF）
    static var compressOnImport: Bool {
        get { UserDefaults.standard.object(forKey: "compressOnImport") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "compressOnImport") }
    }
    static var keepOriginal: Bool {
        get { UserDefaults.standard.bool(forKey: "keepOriginalFile") }
        set { UserDefaults.standard.set(newValue, forKey: "keepOriginalFile") }
    }

    static func fileSize(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
    }

    static func formatSize(_ bytes: Int64) -> String {
        let mb = Double(bytes) / 1_000_000
        return mb >= 100 ? String(format: "%.0fMB", mb) : String(format: "%.1fMB", mb)
    }

    /// 変換する価値があるか（推定ビットレートが256kbpsを十分上回る場合のみ）
    static func shouldCompress(url: URL, duration: Double) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ["wav", "flac", "aiff", "aif", "caf"].contains(ext) { return true }
        guard duration > 1 else { return false }
        let estimatedBps = Double(fileSize(url)) * 8 / duration
        return estimatedBps > 290_000
    }

    /// AAC 256kbpsのm4aへ変換。メタデータ（タイトル等・ジャケット・歌詞）も書き込む
    static func convert(source: URL, to destination: URL, track: Track?,
                        artworkData: Data?) async throws {
        let asset = AVURLAsset(url: source)
        guard let audioTrack = asset.tracks(withMediaType: .audio).first else {
            throw NSError(domain: "MyMusic", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "音声トラックが見つかりません"])
        }
        let reader = try AVAssetReader(asset: asset)
        let readerOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(readerOutput)

        try? FileManager.default.removeItem(at: destination)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .m4a)
        let writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: bitRate,
        ])
        writerInput.expectsMediaDataInRealTime = false
        writer.add(writerInput)
        if let track {
            writer.metadata = metadataItems(track: track, artworkData: artworkData)
        }

        guard reader.startReading(), writer.startWriting() else {
            throw writer.error ?? reader.error
                ?? NSError(domain: "MyMusic", code: 3,
                           userInfo: [NSLocalizedDescriptionKey: "変換を開始できませんでした"])
        }
        writer.startSession(atSourceTime: .zero)

        let queue = DispatchQueue(label: "mymusic.compress")
        var resumed = false
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writerInput.requestMediaDataWhenReady(on: queue) {
                while writerInput.isReadyForMoreMediaData {
                    if let buffer = readerOutput.copyNextSampleBuffer() {
                        writerInput.append(buffer)
                    } else {
                        writerInput.markAsFinished()
                        if !resumed { resumed = true; continuation.resume() }
                        return
                    }
                }
            }
        }
        await writer.finishWriting()
        if writer.status != .completed {
            throw writer.error
                ?? NSError(domain: "MyMusic", code: 4,
                           userInfo: [NSLocalizedDescriptionKey: "変換に失敗しました"])
        }
    }

    private static func metadataItems(track: Track, artworkData: Data?) -> [AVMetadataItem] {
        func item(_ key: AVMetadataKey, _ value: String) -> AVMutableMetadataItem? {
            guard !value.isEmpty else { return nil }
            let m = AVMutableMetadataItem()
            m.keySpace = .common
            m.key = key as NSString
            m.value = value as NSString
            return m
        }
        var items: [AVMetadataItem] = []
        if let i = item(.commonKeyTitle, track.title) { items.append(i) }
        if let i = item(.commonKeyArtist, track.artist) { items.append(i) }
        if let i = item(.commonKeyAlbumName, track.album) { items.append(i) }
        if let artworkData {
            let m = AVMutableMetadataItem()
            m.keySpace = .common
            m.key = AVMetadataKey.commonKeyArtwork as NSString
            m.value = artworkData as NSData
            items.append(m)
        }
        let plain = track.plainLyrics.isEmpty
            ? track.lyrics.map(\.text).joined(separator: "\n") : track.plainLyrics
        if !plain.isEmpty {
            let m = AVMutableMetadataItem()
            m.identifier = .iTunesMetadataLyrics
            m.value = plain as NSString
            items.append(m)
        }
        return items
    }

    /// ライブラリ内の1曲を軽量化。変換前後のサイズを返す（変換不要ならnil）
    @MainActor
    static func compressTrack(_ track: Track, library: LibraryStore) async throws
        -> (before: Int64, after: Int64)? {
        guard let name = track.fileName else { return nil }
        let source = library.documentsURL.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: source.path),
              shouldCompress(url: source, duration: track.duration) else { return nil }
        let before = fileSize(source)
        let base = (name as NSString).deletingPathExtension
        let temp = library.documentsURL.appendingPathComponent(base + ".compressing.m4a")
        let artwork = track.artworkFileName.flatMap {
            try? Data(contentsOf: library.artworkDirectory.appendingPathComponent($0))
        }
        try await convert(source: source, to: temp, track: track, artworkData: artwork)
        let after = fileSize(temp)
        guard after > 0, after < before else {
            try? FileManager.default.removeItem(at: temp)
            return nil
        }
        let dest = library.documentsURL.appendingPathComponent(base + ".m4a")
        if keepOriginal {
            let originals = library.documentsURL.appendingPathComponent("Originals", isDirectory: true)
            try? FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
            let kept = originals.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: kept)
            try? FileManager.default.moveItem(at: source, to: kept)
        } else if source.standardizedFileURL != dest.standardizedFileURL {
            try? FileManager.default.removeItem(at: source)
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: temp, to: dest)
        var updated = track
        updated.fileName = dest.lastPathComponent
        library.update(updated)
        TagWriter.writeLRC(for: updated, beside: dest)
        return (before, after)
    }
}
