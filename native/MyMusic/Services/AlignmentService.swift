import Foundation
import CoreML
import AVFoundation
import Accelerate
import AppleArchive
import System

/// 歌詞タイミング修正モジュール。
/// Demucs vocals-only CoreML + MMS-FA CoreML の逐次実行（個人利用）。
/// モデルはIPAに同梱せず、Hugging Faceから初回ダウンロードする。
/// - Demucs: tlfares/htdemucs-vocals-coreml（33.5MB、Apple Archive内に Vocals.mlmodelc、MIT）
/// - MMS-FA: matthewmorrone/MMS-ForcedAligner-CoreML（582MB zip内に .mlmodelc、CC BY-NC 4.0）
enum AlignmentError: LocalizedError {
    case modelNotDownloaded
    case inferenceFailed(String)
    var errorDescription: String? {
        switch self {
        case .modelNotDownloaded: return "アライメントモデルが未ダウンロードです"
        case .inferenceFailed(let message): return message
        }
    }
}

struct CoreMLAligner {

    // MARK: - モデル管理

    private var modelsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Models", isDirectory: true)
    }
    var demucsModelPath: URL { modelsDirectory.appendingPathComponent("Vocals.mlmodelc", isDirectory: true) }
    var mmsModelPath: URL { modelsDirectory.appendingPathComponent("MMSForcedAligner.mlmodelc", isDirectory: true) }
    var isModelReady: Bool {
        FileManager.default.fileExists(atPath: demucsModelPath.path)
            && FileManager.default.fileExists(atPath: mmsModelPath.path)
    }

    func downloadModels(progress: @escaping (Double) -> Void,
                        status: @escaping (String) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        let demucsWeight = 33.5, mmsWeight = 582.0
        let total = demucsWeight + mmsWeight
        if !fm.fileExists(atPath: demucsModelPath.path) {
            status("Demucsモデルをダウンロード中…")
            let url = URL(string: "https://huggingface.co/tlfares/htdemucs-vocals-coreml/resolve/main/SingAlongModel.aar")!
            let file = try await ModelDownloader.download(url) { p in progress(demucsWeight * p / total) }
            status("Demucsモデルを展開中…")
            try Self.extractAppleArchive(file, to: modelsDirectory)
            try? fm.removeItem(at: file)
            // 展開先がサブフォルダだった場合は探して移動
            if !fm.fileExists(atPath: demucsModelPath.path),
               let found = Self.findModel(named: "Vocals.mlmodelc", in: modelsDirectory) {
                try fm.moveItem(at: found, to: demucsModelPath)
            }
        }
        progress(demucsWeight / total)
        if !fm.fileExists(atPath: mmsModelPath.path) {
            status("MMS-FAモデルをダウンロード中…（約582MB）")
            let url = URL(string: "https://huggingface.co/matthewmorrone/MMS-ForcedAligner-CoreML/resolve/main/MMSForcedAligner.mlmodelc.zip")!
            let file = try await ModelDownloader.download(url) { p in
                progress((demucsWeight + mmsWeight * p) / total)
            }
            status("MMS-FAモデルを展開中…")
            try ZipExtractor.extract(zipURL: file, to: modelsDirectory)
            try? fm.removeItem(at: file)
            if !fm.fileExists(atPath: mmsModelPath.path),
               let found = Self.findModel(named: "MMSForcedAligner.mlmodelc", in: modelsDirectory) {
                try fm.moveItem(at: found, to: mmsModelPath)
            }
        }
        progress(1.0)
        status(isModelReady ? "モデルのダウンロードが完了しました" : "モデルの配置に失敗しました")
        if !isModelReady { throw AlignmentError.inferenceFailed("モデルの配置に失敗しました") }
    }

    private static func findModel(named name: String, in directory: URL) -> URL? {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: nil) else { return nil }
        for case let url as URL in enumerator where url.lastPathComponent == name {
            return url
        }
        return nil
    }

    private static func extractAppleArchive(_ archive: URL, to destination: URL) throws {
        guard let readStream = ArchiveByteStream.fileStream(
                path: FilePath(archive.path), mode: .readOnly, options: [],
                permissions: FilePermissions(rawValue: 0o644)),
              let decompress = ArchiveByteStream.decompressionStream(readingFrom: readStream),
              let decode = ArchiveStream.decodeStream(readingFrom: decompress),
              let extract = ArchiveStream.extractStream(
                extractingTo: FilePath(destination.path),
                flags: [.ignoreOperationNotPermitted]) else {
            throw AlignmentError.inferenceFailed("Demucsモデルの展開に失敗しました")
        }
        defer {
            try? extract.close()
            try? decode.close()
            try? decompress.close()
            try? readStream.close()
        }
        _ = try ArchiveStream.process(readingFrom: decode, writingTo: extract)
    }

    // MARK: - 推論

    func align(audioURL: URL, lines: [LyricLine]) async throws -> [LyricLine] {
        try await align(audioURL: audioURL, lines: lines, progress: { _ in }, status: { _ in })
    }

    func align(audioURL: URL, lines: [LyricLine],
               progress: @escaping (Double) -> Void,
               status: @escaping (String) -> Void) async throws -> [LyricLine] {
        guard isModelReady else { throw AlignmentError.modelNotDownloaded }
        let texts = lines.map { $0.text }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !texts.isEmpty else { throw AlignmentError.inferenceFailed("歌詞がありません") }

        status("音声を読み込み中…"); progress(0.02)
        let (left, right) = try Self.decodeStereo44k(url: audioURL)
        let duration = Double(left.count) / 44100.0
        try Task.checkCancellation()

        // 1) Demucsボーカル分離（失敗時は原音モノラルで続行し、その旨を表示）
        status("ボーカルを分離中…（数分かかることがあります）")
        var vocalsMono: [Float]
        do {
            vocalsMono = try await separateVocals(left: left, right: right) { p in
                progress(0.05 + 0.45 * p)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            status("ボーカル分離に失敗したので原音で続けます：\(error.localizedDescription)")
            vocalsMono = zip(left, right).map { ($0 + $1) * 0.5 }
        }
        try Task.checkCancellation()

        // 2) 16kHzモノラル化 → MMS-FA emission
        status("歌詞のタイミングを解析中…"); progress(0.55)
        let mono16k = Self.resample(vocalsMono, from: 44100, to: 16000)
        vocalsMono = []
        let emissions = try await mmsEmissions(mono16k) { p in progress(0.55 + 0.35 * p) }
        try Task.checkCancellation()

        // 3) ローマ字化 → CTC Viterbi
        status("歌詞行に割り当て中…"); progress(0.92)
        let starts = try Self.viterbiLineStarts(emissions: emissions, lines: texts)
        guard starts.count == texts.count else {
            throw AlignmentError.inferenceFailed("割り当て結果の行数が合いません")
        }

        // 単調性ガード＋範囲クランプ
        var result: [LyricLine] = []
        var prev = 0.0
        var idx = 0
        for line in lines {
            if line.text.trimmingCharacters(in: .whitespaces).isEmpty {
                result.append(line); continue
            }
            var t = min(max(starts[idx], prev), max(duration - 0.1, 0))
            if idx > 0 { t = max(t, prev + 0.05) }
            result.append(LyricLine(id: line.id, time: t, text: line.text))
            prev = t; idx += 1
        }
        // 旧タイミングとの中央値ずれを報告
        let shifts = zip(result, lines).map { $0.time - $1.time }.sorted()
        if !shifts.isEmpty {
            let median = shifts[shifts.count / 2]
            status(String(format: "アライメント完了（中央値で%+.2f秒ずらしました）", median))
        }
        progress(1.0)
        return result
    }

    // MARK: 音声デコード

    private static func decodeStereo44k(url: URL) throws -> ([Float], [Float]) {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first else {
            throw AlignmentError.inferenceFailed("音声トラックが見つかりません")
        }
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        guard reader.startReading() else {
            throw AlignmentError.inferenceFailed("音声を読み込めませんでした")
        }
        var left: [Float] = []; var right: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            var length = 0; var pointer: UnsafeMutablePointer<Int8>?
            CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                        totalLengthOut: &length, dataPointerOut: &pointer)
            guard let pointer else { continue }
            let frames = length / (MemoryLayout<Float>.size * 2)
            pointer.withMemoryRebound(to: Float.self, capacity: frames * 2) { p in
                for i in 0..<frames { left.append(p[i * 2]); right.append(p[i * 2 + 1]) }
            }
        }
        guard !left.isEmpty else { throw AlignmentError.inferenceFailed("音声データが空です") }
        return (left, right)
    }

    private static func resample(_ x: [Float], from: Double, to: Double) -> [Float] {
        let count = Int(Double(x.count) * to / from)
        var out = [Float](repeating: 0, count: count)
        let ratio = from / to
        for i in 0..<count {
            let pos = Double(i) * ratio
            let j = Int(pos)
            let frac = Float(pos - Double(j))
            let a = x[min(j, x.count - 1)]
            let b = x[min(j + 1, x.count - 1)]
            out[i] = a + (b - a) * frac
        }
        return out
    }

    // MARK: Demucs

    private func separateVocals(left: [Float], right: [Float],
                                progress: @escaping (Double) -> Void) async throws -> [Float] {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU // ANEはfp16オーバーフローで不可（モデルカード記載）
        let model = try MLModel(contentsOf: demucsModelPath, configuration: config)
        let inputs = model.modelDescription.inputDescriptionsByName
        guard inputs["mix"] != nil, inputs["spec"] != nil else {
            throw AlignmentError.inferenceFailed(
                "Demucsの入力仕様が想定と違います（\(inputs.keys.sorted().joined(separator: ","))）")
        }
        let segment = 343_980
        let stride = segment * 3 / 4
        var out = [Float](repeating: 0, count: left.count)
        var weight = [Float](repeating: 0, count: left.count)
        // 三角窓（apply_modelのブレンド）
        var tri = [Float](repeating: 0, count: segment)
        for i in 0..<segment {
            tri[i] = Float(min(i, segment - 1 - i)) / Float(segment / 2) + 0.001
        }
        var start = 0
        var done = 0
        let totalSegments = max(1, (left.count + stride - 1) / stride)
        while start < left.count {
            try Task.checkCancellation()
            var segL = [Float](repeating: 0, count: segment)
            var segR = [Float](repeating: 0, count: segment)
            let n = min(segment, left.count - start)
            for i in 0..<n { segL[i] = left[start + i]; segR[i] = right[start + i] }
            let (vocL, vocR) = try Self.demucsSegment(model: model, left: segL, right: segR)
            for i in 0..<n {
                out[start + i] += (vocL[i] + vocR[i]) * 0.5 * tri[i]
                weight[start + i] += tri[i]
            }
            done += 1
            progress(Double(done) / Double(totalSegments))
            if start + segment >= left.count { break }
            start += stride
            await Task.yield()
        }
        for i in 0..<out.count where weight[i] > 0 { out[i] /= weight[i] }
        return out
    }

    private static func demucsSegment(model: MLModel, left: [Float], right: [Float])
        throws -> ([Float], [Float]) {
        let segment = left.count
        // 正規化（Demucs apply_model方式）
        var mean: Float = 0
        for i in 0..<segment { mean += left[i] + right[i] }
        mean /= Float(segment * 2)
        var variance: Float = 0
        for i in 0..<segment {
            variance += (left[i] - mean) * (left[i] - mean)
            variance += (right[i] - mean) * (right[i] - mean)
        }
        let std = max(sqrt(variance / Float(segment * 2)), 1e-8)
        let normL = left.map { ($0 - mean) / std }
        let normR = right.map { ($0 - mean) / std }

        let specL = stft(normL) // [2048][336] complex as (re, im) flat
        let specR = stft(normR)
        // spec正規化（スカラー平均/標準偏差）
        var sMean: Float = 0; var sCount = 0
        for v in specL.re { sMean += v }; for v in specL.im { sMean += v }
        for v in specR.re { sMean += v }; for v in specR.im { sMean += v }
        sCount = (specL.re.count + specL.im.count) * 2
        sMean /= Float(sCount)
        var sVar: Float = 0
        for v in specL.re { sVar += (v - sMean) * (v - sMean) }
        for v in specL.im { sVar += (v - sMean) * (v - sMean) }
        for v in specR.re { sVar += (v - sMean) * (v - sMean) }
        for v in specR.im { sVar += (v - sMean) * (v - sMean) }
        let sStd = max(sqrt(sVar / Float(sCount)), 1e-8)

        let mix = try MLMultiArray(shape: [NSNumber(value: 1), NSNumber(value: 2), NSNumber(value: segment)], dataType: .float32)
        let mixPtr = mix.dataPointer.bindMemory(to: Float.self, capacity: segment * 2)
        for i in 0..<segment { mixPtr[i] = normL[i]; mixPtr[segment + i] = normR[i] }

        let bins = 2048, frames = 336
        let spec = try MLMultiArray(shape: [NSNumber(value: 1), NSNumber(value: 4), NSNumber(value: bins), NSNumber(value: frames)],
                                    dataType: .float32)
        let specPtr = spec.dataPointer.bindMemory(to: Float.self, capacity: 4 * bins * frames)
        let channels = [specL.re, specL.im, specR.re, specR.im]
        for c in 0..<4 {
            for i in 0..<(bins * frames) {
                specPtr[c * bins * frames + i] = (channels[c][i] - sMean) / sStd
            }
        }

        let provider = try MLDictionaryFeatureProvider(dictionary: ["mix": mix, "spec": spec])
        let result = try model.prediction(from: provider)
        guard let freq = result.featureValue(for: "freq")?.multiArrayValue,
              let time = result.featureValue(for: "time")?.multiArrayValue else {
            throw AlignmentError.inferenceFailed("Demucsの出力（freq/time）が見つかりません")
        }
        func readChannel(_ array: MLMultiArray, channel: Int, count: Int) -> [Float] {
            // 形状 [1, C, ...] 前提、stridesで読む
            let strides = array.strides.map { $0.intValue }
            let ptr = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
            if strides.count >= 2 {
                let base = channel * strides[1]
                if strides.count == 2 || strides.last == 1 {
                    return (0..<count).map { ptr[base + $0] }
                }
            }
            return (0..<count).map { ptr[channel * count + $0] }
        }
        let fLre = readChannel(freq, channel: 0, count: bins * frames).map { $0 * sStd + sMean }
        let fLim = readChannel(freq, channel: 1, count: bins * frames).map { $0 * sStd + sMean }
        let fRre = readChannel(freq, channel: 2, count: bins * frames).map { $0 * sStd + sMean }
        let fRim = readChannel(freq, channel: 3, count: bins * frames).map { $0 * sStd + sMean }
        let tL = readChannel(time, channel: 0, count: segment)
        let tR = readChannel(time, channel: 1, count: segment)
        let istftL = istft(re: fLre, im: fLim, length: segment)
        let istftR = istft(re: fRre, im: fRim, length: segment)
        let vocL = (0..<segment).map { (istftL[$0] + tL[$0]) * std + mean }
        let vocR = (0..<segment).map { (istftR[$0] + tR[$0]) * std + mean }
        return (vocL, vocR)
    }

    // MARK: STFT / iSTFT（n_fft 4096, hop 1024, Hann, normalized）

    private static func stft(_ x: [Float]) -> (re: [Float], im: [Float]) {
        let nFFT = 4096, hop = 1024, bins = 2048
        let frames = 336
        var window = [Float](repeating: 0, count: nFFT)
        vDSP_hann_window(&window, vDSP_Length(nFFT), Int32(vDSP_HANN_NORM))
        // center padding（reflect）
        var padded = [Float](repeating: 0, count: x.count + nFFT)
        for i in 0..<(nFFT / 2) { padded[i] = x[min(nFFT / 2 - i, x.count - 1)] }
        for i in 0..<x.count { padded[nFFT / 2 + i] = x[i] }
        for i in 0..<(nFFT / 2) {
            padded[nFFT / 2 + x.count + i] = x[max(x.count - 2 - i, 0)]
        }
        var re = [Float](repeating: 0, count: bins * frames)
        var im = [Float](repeating: 0, count: bins * frames)
        guard let setup = vDSP_create_fftsetup(12, FFTRadix(kFFTRadix2)) else { return (re, im) }
        defer { vDSP_destroy_fftsetup(setup) }
        var real = [Float](repeating: 0, count: nFFT / 2)
        var imag = [Float](repeating: 0, count: nFFT / 2)
        let scale: Float = 1.0 / 64.0 // normalized STFT
        for f in 0..<frames {
            let offset = f * hop
            // 実数FFT用に偶数/奇数を詰める
            for i in 0..<(nFFT / 2) {
                real[i] = padded[offset + i * 2] * window[i * 2]
                imag[i] = padded[offset + i * 2 + 1] * window[i * 2 + 1]
            }
            real.withUnsafeMutableBufferPointer { rp in
                imag.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    vDSP_fft_zrip(setup, &split, 1, 12, FFTDirection(kFFTDirection_Forward))
                }
            }
            // zripの詰め方を通常の複素スペクトルへ展開
            re[0 * frames + f] = real[0] * scale
            im[0 * frames + f] = 0
            for k in 1..<(nFFT / 2) {
                let a = real[k], b = imag[k]
                let c = real[nFFT / 2 - k], d = imag[nFFT / 2 - k]
                re[k * frames + f] = 0.5 * (a + c) * scale
                im[k * frames + f] = 0.5 * (b - d) * scale
            }
        }
        return (re, im)
    }

    private static func istft(re: [Float], im: [Float], length: Int) -> [Float] {
        let nFFT = 4096, hop = 1024, bins = 2048, frames = 336
        var window = [Float](repeating: 0, count: nFFT)
        vDSP_hann_window(&window, vDSP_Length(nFFT), Int32(vDSP_HANN_NORM))
        var out = [Float](repeating: 0, count: length + nFFT)
        var envelope = [Float](repeating: 0, count: length + nFFT)
        guard let setup = vDSP_create_fftsetup(12, FFTRadix(kFFTRadix2)) else {
            return [Float](repeating: 0, count: length)
        }
        defer { vDSP_destroy_fftsetup(setup) }
        var real = [Float](repeating: 0, count: nFFT / 2)
        var imag = [Float](repeating: 0, count: nFFT / 2)
        for f in 0..<frames {
            // 通常スペクトル → zrip形式へ詰め直す（stftの逆変換）
            real[0] = re[0 * frames + f] * 64.0
            imag[0] = 0
            for k in 1..<(nFFT / 2) {
                let rk = re[k * frames + f] * 64.0
                let ik = im[k * frames + f] * 64.0
                let rnk = re[(nFFT / 2 - k) * frames + f] * 64.0
                let ink = im[(nFFT / 2 - k) * frames + f] * 64.0
                real[k] = rk + rnk
                imag[k] = ik - ink
            }
            real.withUnsafeMutableBufferPointer { rp in
                imag.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    vDSP_fft_zrip(setup, &split, 1, 12, FFTDirection(kFFTDirection_Inverse))
                }
            }
            let offset = f * hop
            let norm: Float = 1.0 / Float(nFFT)
            for i in 0..<(nFFT / 2) {
                out[offset + i * 2] += real[i] * norm * window[i * 2]
                out[offset + i * 2 + 1] += imag[i] * norm * window[i * 2 + 1]
                envelope[offset + i * 2] += window[i * 2] * window[i * 2]
                envelope[offset + i * 2 + 1] += window[i * 2 + 1] * window[i * 2 + 1]
            }
        }
        var result = [Float](repeating: 0, count: length)
        for i in 0..<length {
            let e = envelope[nFFT / 2 + i]
            result[i] = e > 1e-8 ? out[nFFT / 2 + i] / e : 0
        }
        return result
    }

    // MARK: MMS-FA

    /// 50fps・29ラベルのlog確率emissionを返す
    private func mmsEmissions(_ mono16k: [Float],
                              progress: @escaping (Double) -> Void) async throws -> [[Float]] {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        let model = try MLModel(contentsOf: mmsModelPath, configuration: config)
        guard let input = model.modelDescription.inputDescriptionsByName.first(
            where: { $0.value.type == .multiArray }) else {
            throw AlignmentError.inferenceFailed("MMS-FAの入力が見つかりません")
        }
        let shape = input.value.multiArrayConstraint?.shape.map { $0.intValue } ?? []
        // 固定長入力ならその長さ、そうでなければ20秒窓
        let fixed = shape.last.flatMap { $0 > 16000 ? $0 : nil }
        let window = fixed ?? 320_000
        let overlap = min(32_000, window / 4)
        let stride = window - overlap
        var emissions: [[Float]] = []
        var start = 0
        let total = max(1, (mono16k.count + stride - 1) / stride)
        var done = 0
        while start < mono16k.count {
            try Task.checkCancellation()
            var chunk = [Float](repeating: 0, count: window)
            let n = min(window, mono16k.count - start)
            for i in 0..<n { chunk[i] = mono16k[start + i] }
            let part = try Self.mmsWindow(model: model, inputName: input.key,
                                          shape: shape, samples: chunk)
            // 重なり分（先頭overlap/2と末尾overlap/2）を捨てて継ぐ
            let trimFrames = overlap / 320 // 16kHz / 50fps = 320サンプル/フレーム
            let from = start == 0 ? 0 : trimFrames / 2
            let to = start + window >= mono16k.count ? part.count : part.count - trimFrames / 2
            if from < to { emissions.append(contentsOf: part[from..<to]) }
            done += 1
            progress(Double(done) / Double(total))
            if start + window >= mono16k.count { break }
            start += stride
            await Task.yield()
        }
        guard emissions.count > 10 else {
            throw AlignmentError.inferenceFailed("MMS-FAの出力が短すぎます")
        }
        return emissions
    }

    private static func mmsWindow(model: MLModel, inputName: String,
                                  shape: [Int], samples: [Float]) throws -> [[Float]] {
        let dims: [NSNumber]
        switch shape.count {
        case 1: dims = [NSNumber(value: samples.count)]
        case 2: dims = [1, NSNumber(value: samples.count)]
        case 3: dims = [1, 1, NSNumber(value: samples.count)]
        default: dims = [1, NSNumber(value: samples.count)]
        }
        let array = try MLMultiArray(shape: dims, dataType: .float32)
        let ptr = array.dataPointer.bindMemory(to: Float.self, capacity: samples.count)
        for i in 0..<samples.count { ptr[i] = samples[i] }
        let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: array])
        let result: MLFeatureProvider
        do {
            result = try model.prediction(from: provider)
        } catch {
            throw AlignmentError.inferenceFailed(
                "MMS-FA推論に失敗（入力 \(inputName) 形状 \(shape)）：\(error.localizedDescription)")
        }
        // 28/29次元を持つ出力を探す
        for name in result.featureNames {
            guard let out = result.featureValue(for: name)?.multiArrayValue else { continue }
            let s = out.shape.map { $0.intValue }
            guard let labelDim = s.firstIndex(where: { $0 == 29 || $0 == 28 }) else { continue }
            let labels = s[labelDim]
            let frames = out.count / labels
            guard frames > 0 else { continue }
            let strides = out.strides.map { $0.intValue }
            let p = out.dataPointer.bindMemory(to: Float.self, capacity: out.count)
            var rows: [[Float]] = []
            rows.reserveCapacity(frames)
            // フレーム軸はラベル軸以外で最大の次元
            var frameAxis = -1; var frameSize = 0
            for (i, d) in s.enumerated() where i != labelDim && d > frameSize {
                frameSize = d; frameAxis = i
            }
            guard frameAxis >= 0 else { continue }
            for f in 0..<frames {
                var row = [Float](repeating: -20, count: 29)
                for l in 0..<labels {
                    row[l] = p[f * strides[frameAxis] + l * strides[labelDim]]
                }
                rows.append(row)
            }
            // logitsならlogSoftmax、log確率ならそのまま
            let sampleMax = rows.prefix(50).flatMap { $0 }.max() ?? 0
            if sampleMax > 0.01 {
                rows = rows.map { row in
                    let m = row.max() ?? 0
                    let sum = row.reduce(Float(0)) { $0 + exp($1 - m) }
                    let logSum = m + log(max(sum, 1e-12))
                    return row.map { $0 - logSum }
                }
            }
            return rows
        }
        let desc = result.featureNames.joined(separator: ",")
        throw AlignmentError.inferenceFailed("MMS-FAの出力仕様が想定と違います（\(desc)）")
    }

    // MARK: CTC Viterbi

    /// torchaudio MMS_FA辞書（blank=0, star=28）
    private static let mmsDict: [Character: Int] = [
        "a": 1, "i": 2, "e": 3, "n": 4, "o": 5, "u": 6, "t": 7, "s": 8,
        "r": 9, "m": 10, "k": 11, "l": 12, "d": 13, "g": 14, "h": 15,
        "y": 16, "b": 17, "p": 18, "w": 19, "c": 20, "v": 21, "j": 22,
        "z": 23, "f": 24, "'": 25, "q": 26, "x": 27,
    ]

    private static func viterbiLineStarts(emissions: [[Float]], lines: [String]) throws -> [Double] {
        // トークン列：star, 行1の文字…, star, 行2…, star
        var tokens: [Int] = [28]
        var lineTokenIndex: [Int] = [] // 各行の先頭文字のtokens内位置
        for line in lines {
            let roma = romaji(line).filter { mmsDict[$0] != nil }
            lineTokenIndex.append(tokens.count)
            tokens.append(contentsOf: roma.map { mmsDict[$0]! })
            tokens.append(28)
        }
        // blankを挟んだ拡張列
        var ext: [Int] = []
        for t in tokens { ext.append(0); ext.append(t) }
        ext.append(0)
        let states = ext.count
        let frames = emissions.count
        guard frames >= states / 2 else {
            throw AlignmentError.inferenceFailed("音声が歌詞に対して短すぎます")
        }
        let negInf: Float = -1e30
        var prevScore = [Float](repeating: negInf, count: states)
        var curScore = [Float](repeating: negInf, count: states)
        prevScore[0] = emissions[0][0]
        if states > 1 { prevScore[1] = emissions[0][ext[1]] }
        // バックポインタ：遷移元オフセット(0,1,2)
        var back = [Int8](repeating: 0, count: frames * states)
        for f in 1..<frames {
            let emit = emissions[f]
            for s in 0..<states {
                var best = prevScore[s]; var bestOff: Int8 = 0
                if s >= 1, prevScore[s - 1] > best { best = prevScore[s - 1]; bestOff = 1 }
                if s >= 2, ext[s] != 0, ext[s] != ext[s - 2], prevScore[s - 2] > best {
                    best = prevScore[s - 2]; bestOff = 2
                }
                curScore[s] = best + emit[ext[s]]
                back[f * states + s] = bestOff
            }
            swap(&prevScore, &curScore)
        }
        var state = states - 1
        if states >= 2, prevScore[states - 2] > prevScore[state] { state = states - 2 }
        // 経路復元：各拡張状態が最初に現れたフレーム
        var firstFrame = [Int](repeating: frames - 1, count: states)
        var s = state
        for f in stride(from: frames - 1, through: 0, by: -1) {
            firstFrame[s] = f
            if f > 0 { s -= Int(back[f * states + s]) }
            if s < 0 { s = 0 }
        }
        // 行先頭文字の拡張状態 = tokens位置*2+1
        return lineTokenIndex.map { Double(firstFrame[$0 * 2 + 1]) * 0.02 }
    }

    /// CFStringTokenizerによる漢字→ローマ字変換（MeCab不要）
    static func romaji(_ text: String) -> String {
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        return (mutable as String).lowercased()
    }
}

/// 手動オフセット補正（アライメント未使用時のフォールバック）
enum ManualAlignment {
    static func apply(offset: Double, to lines: [LyricLine]) -> [LyricLine] {
        lines.map { LyricLine(id: $0.id, time: max(0, $0.time + offset), text: $0.text) }
    }
}

/// 進捗付きモデルダウンロード
private final class ModelDownloader: NSObject, URLSessionDownloadDelegate {
    private var continuation: CheckedContinuation<URL, Error>?
    private var onProgress: ((Double) -> Void)?
    private var session: URLSession?

    static func download(_ url: URL, progress: @escaping (Double) -> Void) async throws -> URL {
        let downloader = ModelDownloader()
        return try await downloader.run(url, progress: progress)
    }

    private func run(_ url: URL, progress: @escaping (Double) -> Void) async throws -> URL {
        onProgress = progress
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        self.session = session
        defer { session.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + "-" + (downloadTask.originalRequest?.url?.lastPathComponent ?? "model"))
        do {
            try FileManager.default.moveItem(at: location, to: destination)
            continuation?.resume(returning: destination)
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            continuation?.resume(throwing: error)
            continuation = nil
        }
    }
}
