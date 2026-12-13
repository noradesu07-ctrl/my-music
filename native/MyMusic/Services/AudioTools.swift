import Foundation
import AVFoundation

/// 波形ピーク抽出・無音検出・トリミング書き出し
/// MP3エンコードはLAME xcframework未同梱のため m4a 保持が既定。
/// （将来 LAME を SPM で追加すれば encodeMP3 を差し替え可能）
enum AudioTools {
    /// 波形表示用ピーク（0...1）。AVAssetReaderでPCM化して集計
    static func waveformPeaks(url: URL, buckets: Int = 200) async -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return [] }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: 16000,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        guard reader.startReading() else { return [] }

        var samples: [Float] = []
        samples.reserveCapacity(16000 * 60)
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            var length = 0
            var pointer: UnsafeMutablePointer<Int8>?
            CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                        totalLengthOut: &length, dataPointerOut: &pointer)
            guard let pointer, length >= 2 else { continue }
            let count = length / 2
            pointer.withMemoryRebound(to: Int16.self, capacity: count) { int16s in
                for i in 0..<count {
                    samples.append(abs(Float(int16s[i]) / 32768.0))
                }
            }
        }
        guard !samples.isEmpty else { return [] }
        let per = max(1, samples.count / buckets)
        var peaks: [Float] = []
        peaks.reserveCapacity(buckets)
        var i = 0
        while i < samples.count {
            let end = min(i + per, samples.count)
            peaks.append(samples[i..<end].max() ?? 0)
            i += per
        }
        let maxPeak = peaks.max() ?? 1
        if maxPeak > 0 { peaks = peaks.map { $0 / maxPeak } }
        return peaks
    }

    /// 先頭/末尾の無音区間からトリミング提案（秒）
    static func suggestTrim(peaks: [Float], duration: Double,
                            threshold: Float = 0.04) -> (start: Double, end: Double) {
        guard !peaks.isEmpty, duration > 0 else { return (0, duration) }
        let perBucket = duration / Double(peaks.count)
        var first = 0
        while first < peaks.count, peaks[first] < threshold { first += 1 }
        var last = peaks.count - 1
        while last > first, peaks[last] < threshold { last -= 1 }
        let start = max(0, Double(first) * perBucket - 0.3)
        let end = min(duration, Double(last + 1) * perBucket + 0.5)
        return (start, end)
    }

    /// AVAssetExportSessionでトリミング書き出し（m4a）
    static func exportTrimmed(source: URL, start: Double, end: Double,
                              to destination: URL) async throws {
        let asset = AVURLAsset(url: source)
        guard let session = AVAssetExportSession(asset: asset,
                                                 presetName: AVAssetExportPresetAppleM4A) else {
            throw NSError(domain: "MyMusic", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "書き出しセッションを作れませんでした"])
        }
        session.outputURL = destination
        session.outputFileType = .m4a
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            end: CMTime(seconds: end, preferredTimescale: 600))
        try? FileManager.default.removeItem(at: destination)
        await session.export()
        if let error = session.error { throw error }
    }

    /// MP3化（現状は未対応のため nil。m4a保持で運用）
    /// LAME xcframework (BB9z/LAME-xcframework, LGPL) を追加したらここを実装する。
    static func encodeMP3(source: URL, to destination: URL) async -> Bool {
        false
    }
}
