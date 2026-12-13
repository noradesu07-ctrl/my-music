import Foundation
import AVFoundation
import Accelerate

/// 0.1秒フレームの音響特徴（MV自動トリミング用）
struct AudioFrame {
    var rmsDB: Double = -90
    var zeroCrossing: Double = 0
    var flatness: Double = 1      // スペクトル平坦度（拍手・ノイズで高い）
    var bassRatio: Double = 0     // 250Hz以下のエネルギー比
    var highRatio: Double = 0     // 4kHz以上のエネルギー比
    var flux: Double = 0          // スペクトル変化量（会話で高い）
}

struct AudioAnalysis {
    var peaks: [Float] = []
    var frames: [AudioFrame] = []
    var duration: Double = 0
}

struct AutoTrimResult {
    var start: Double
    var end: Double
    var reason: String
    var confidence: Double
    /// 歌詞時刻から引く秒数。公式音源タイミングの歌詞なら0（トリミング後が公式の0秒）
    var lyricsShift: Double
}

/// 波形ピーク抽出・フレーム解析・MV自動トリミング・トリミング書き出し
/// 自動トリミングはAIを使わない信号処理のみ：
/// 0.1秒フレームのRMS/平坦度/低域比/ゼロ交差/スペクトル変化/ビート規則性から
/// 「音楽らしさ」を出し、候補曲の正式な長さ・歌詞アンカーと合わせて
/// 開始/終了位置を共同最適化する（会話・拍手・ロゴ・無音の間を切る）。
/// MP3エンコードはLAME xcframework未同梱のため m4a 保持が既定。
enum AudioTools {
    static let frameSeconds = 0.1

    // MARK: - 解析（デコードは1回だけ）

    static func analyze(url: URL, buckets: Int = 200) async -> AudioAnalysis {
        let samples = await decodeMono16k(url: url)
        guard !samples.isEmpty else { return AudioAnalysis() }
        return AudioAnalysis(peaks: peaks(from: samples, buckets: buckets),
                             frames: frames(from: samples),
                             duration: Double(samples.count) / 16000.0)
    }

    /// 波形表示用ピーク（0...1）
    static func waveformPeaks(url: URL, buckets: Int = 200) async -> [Float] {
        await analyze(url: url, buckets: buckets).peaks
    }

    private static func decodeMono16k(url: URL) async -> [Float] {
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
        samples.reserveCapacity(16000 * 240)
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
                    samples.append(Float(int16s[i]) / 32768.0)
                }
            }
        }
        return samples
    }

    private static func peaks(from samples: [Float], buckets: Int) -> [Float] {
        guard !samples.isEmpty else { return [] }
        let per = max(1, samples.count / buckets)
        var result: [Float] = []
        result.reserveCapacity(buckets)
        var i = 0
        while i < samples.count {
            let end = min(i + per, samples.count)
            var peak: Float = 0
            for j in i..<end { peak = max(peak, abs(samples[j])) }
            result.append(peak)
            i += per
        }
        let maxPeak = result.max() ?? 1
        if maxPeak > 0 { result = result.map { $0 / maxPeak } }
        return result
    }

    /// 0.1秒ホップ・2048点FFT（Accelerate）でフレーム特徴を抽出。
    /// 5分曲で3000フレーム、FFT 3000回のみで負荷は小さい。
    private static func frames(from samples: [Float]) -> [AudioFrame] {
        let hop = 1600
        let nFFT = 2048
        let half = nFFT / 2
        let count = samples.count / hop
        guard count > 0, let setup = vDSP_create_fftsetup(11, FFTRadix(kFFTRadix2))
        else { return [] }
        defer { vDSP_destroy_fftsetup(setup) }

        var window = [Float](repeating: 0, count: nFFT)
        vDSP_hann_window(&window, vDSP_Length(nFFT), Int32(vDSP_HANN_NORM))

        var result: [AudioFrame] = []
        result.reserveCapacity(count)
        var real = [Float](repeating: 0, count: half)
        var imag = [Float](repeating: 0, count: half)
        var prevMag: [Double]? = nil

        for f in 0..<count {
            let offset = f * hop
            var frame = AudioFrame()
            var sumSq = 0.0
            var crossings = 0
            var prevSign: Float = samples[offset] >= 0 ? 1 : -1
            for i in 0..<hop {
                let v = samples[offset + i]
                sumSq += Double(v) * Double(v)
                let sign: Float = v >= 0 ? 1 : -1
                if sign != prevSign { crossings += 1 }
                prevSign = sign
            }
            let rms = sqrt(sumSq / Double(hop))
            frame.rmsDB = 20 * log10(rms + 1e-9)
            frame.zeroCrossing = Double(crossings) / Double(hop)

            for i in 0..<half {
                let a = offset + i * 2
                let b = a + 1
                real[i] = (a < samples.count ? samples[a] : 0) * window[i * 2]
                imag[i] = (b < samples.count ? samples[b] : 0) * window[i * 2 + 1]
            }
            real.withUnsafeMutableBufferPointer { rp in
                imag.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!,
                                                imagp: ip.baseAddress!)
                    vDSP_fft_zrip(setup, &split, 1, 11, FFTDirection(kFFTDirection_Forward))
                }
            }
            // 50Hz〜8kHz（bin 7...1023, 7.8125Hz/bin）のマグニチュード
            var mag = [Double](repeating: 0, count: half)
            for k in 1..<half {
                let a = Double(real[k]), b = Double(imag[k])
                let c = Double(real[half - k]), d = Double(imag[half - k])
                let re = 0.5 * (a + c), im = 0.5 * (b - d)
                mag[k] = sqrt(re * re + im * im) + 1e-9
            }
            var logSum = 0.0, magSum = 0.0
            var totalPower = 0.0, bassPower = 0.0, highPower = 0.0
            var fluxSum = 0.0
            for k in 7..<half {
                let m = mag[k]
                logSum += log(m)
                magSum += m
                let power = m * m
                totalPower += power
                if k < 32 { bassPower += power }        // <250Hz
                if k > 512 { highPower += power }       // >4kHz
                if let prevMag, m > prevMag[k] { fluxSum += m - prevMag[k] }
            }
            let bins = Double(half - 7)
            frame.flatness = exp(logSum / bins) / (magSum / bins)
            if totalPower > 0 {
                frame.bassRatio = bassPower / totalPower
                frame.highRatio = highPower / totalPower
            }
            frame.flux = prevMag == nil ? 0 : fluxSum / (magSum + 1e-9)
            prevMag = mag
            result.append(frame)
        }
        return result
    }

    // MARK: - 音楽らしさスコア

    private static func clamp01(_ x: Double) -> Double { min(1, max(0, x)) }

    private static func smooth(_ a: [Double], _ width: Int) -> [Double] {
        guard width > 1, !a.isEmpty else { return a }
        let half = width / 2
        var prefix = [Double](repeating: 0, count: a.count + 1)
        for i in 0..<a.count { prefix[i + 1] = prefix[i] + a[i] }
        return (0..<a.count).map { i in
            let lo = max(0, i - half)
            let hi = min(a.count, i + (width - half))
            return (prefix[hi] - prefix[lo]) / Double(hi - lo)
        }
    }

    private static func percentile(_ a: [Double], _ p: Double) -> Double {
        guard !a.isEmpty else { return 0 }
        let sorted = a.sorted()
        let idx = min(sorted.count - 1, max(0, Int(p * Double(sorted.count))))
        return sorted[idx]
    }

    /// フレームごとの (音楽らしさ 0...1, 音があるか 0...1)
    private static func musicScores(_ frames: [AudioFrame])
        -> (music: [Double], activity: [Double], referenceDB: Double) {
        let n = frames.count
        guard n > 0 else { return ([], [], -90) }
        let db = frames.map(\.rmsDB)
        let reference = percentile(db, 0.9)
        // 適応しきい値：曲の大きい部分から40dB下までを「音あり」とする
        // （静かなピアノイントロを無音扱いしないため固定値ではなく相対値）
        let threshold = reference - 40
        let activity = db.map { 1.0 / (1.0 + exp(-($0 - threshold) / 5.0)) }
        let sustain = smooth(activity.map { $0 > 0.5 ? 1.0 : 0.0 }, 15)
        let fluxSmooth = smooth(frames.map(\.flux), 5)
        let dbMean = smooth(db, 21)
        let dbSqMean = smooth(db.map { $0 * $0 }, 21)

        // ビート規則性：オンセット包絡の自己相関（lag 0.3〜1.0秒、4秒窓）
        let onset = (0..<n).map { clamp01(frames[$0].flux * 3) * activity[$0] }
        var beat = [Double](repeating: 0, count: n)
        let window = 40
        for i in 0..<n {
            let lo = max(0, i - window / 2)
            let hi = min(n, lo + window)
            guard hi - lo > 12 else { continue }
            let seg = Array(onset[lo..<hi])
            let mean = seg.reduce(0, +) / Double(seg.count)
            let centered = seg.map { $0 - mean }
            let denom = centered.reduce(0) { $0 + $1 * $1 } + 1e-9
            var best = 0.0
            for lag in 3...10 where lag < centered.count {
                var sum = 0.0
                for j in 0..<(centered.count - lag) {
                    sum += centered[j] * centered[j + lag]
                }
                best = max(best, sum / denom)
            }
            beat[i] = clamp01(best * 1.6)
        }

        var music = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let f = frames[i]
            let harmonic = clamp01((0.55 - f.flatness) / 0.40)
            let bass = clamp01(f.bassRatio / 0.22)
            let zcrScore = clamp01((0.32 - f.zeroCrossing) / 0.22)
            let highScore = clamp01((0.35 - f.highRatio) / 0.30)
            let fluxScore = clamp01((0.18 - fluxSmooth[i]) / 0.14)
            let dbStd = sqrt(max(0, dbSqMean[i] - dbMean[i] * dbMean[i]))
            let varScore = clamp01((15 - dbStd) / 10)
            let base = 0.26 * harmonic + 0.18 * bass + 0.10 * zcrScore
                + 0.08 * highScore + 0.20 * pow(sustain[i], 1.5)
                + 0.10 * fluxScore + 0.08 * varScore
            let onsetBonus = 0.10 * beat[i] * clamp01(onset[i] * 2)
            music[i] = activity[i] * clamp01(base * (0.78 + 0.22 * beat[i]) + onsetBonus)
        }
        return (smooth(music, 5), activity, reference)
    }

    /// 音楽が続く区間（0.8秒までの途切れは許容）
    private static func sustainedRuns(_ music: [Double]) -> [(Int, Int)] {
        var runs: [(Int, Int)] = []
        var i = 0
        let n = music.count
        while i < n {
            if music[i] >= 0.5 {
                var j = i
                var gap = 0
                while j < n {
                    if music[j] >= 0.5 { gap = 0 } else {
                        gap += 1
                        if gap > 8 { break }
                    }
                    j += 1
                }
                let end = j - gap
                if end - i >= 15 { runs.append((i, end)) }
                i = max(j, i + 1)
            } else {
                i += 1
            }
        }
        return runs
    }

    // MARK: - 自動トリミング

    /// 先頭/末尾の無音区間からトリミング提案（秒、波形のみの簡易版）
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

    /// MV自動トリミング本体。
    /// 開始/終了候補を全探索し、コスト最小の組み合わせを選ぶ：
    ///  - 音楽を切るペナルティ（重い）
    ///  - 冒頭/末尾に会話・拍手・無音を残すペナルティ
    ///  - 候補曲の正式な長さとの差
    ///  - 本編（8秒以上続く音楽区間）から離れるペナルティ
    /// 歌詞アンカーは硬い制約：ファイル基準タイミングなら初行前・最終行後を切らない。
    /// 公式音源基準（候補より8秒以上長く、歌詞が候補内に収まる）なら
    /// 終了位置が最終行を切らないことだけを制約し、歌詞シフトは0にする。
    static func autoTrim(frames: [AudioFrame], peaks: [Float], duration: Double,
                         candidateDuration: Double,
                         lyrics: [LyricLine]) -> AutoTrimResult {
        let none = AutoTrimResult(start: 0, end: duration, reason: "",
                                  confidence: 0, lyricsShift: 0)
        guard duration > 20, frames.count > 200 else {
            // 解析できない場合は従来の無音検出だけ
            let s = suggestTrim(peaks: peaks, duration: duration)
            if s.start > 1 || duration - s.end > 1 {
                return AutoTrimResult(start: s.start, end: s.end,
                                      reason: "自動トリミング：無音部分（手動調整もできるよ）",
                                      confidence: 0.4, lyricsShift: s.start)
            }
            return none
        }

        let dt = frameSeconds
        let (music, activity, referenceDB) = musicScores(frames)
        let n = music.count
        let runs = sustainedRuns(music)
        let mainRuns = runs.filter { $0.1 - $0.0 >= 80 }
        let effectiveRuns = mainRuns.isEmpty ? runs : mainRuns
        let firstRun = effectiveRuns.first?.0
        let lastRun = effectiveRuns.last?.1

        var prefixMusic = [Double](repeating: 0, count: n + 1)
        var prefixNonMusic = [Double](repeating: 0, count: n + 1)
        var prefixSilence = [Double](repeating: 0, count: n + 1)
        for i in 0..<n {
            prefixMusic[i + 1] = prefixMusic[i] + music[i] * dt
            prefixNonMusic[i + 1] = prefixNonMusic[i] + activity[i] * (1 - music[i]) * dt
            prefixSilence[i + 1] = prefixSilence[i] + (1 - activity[i]) * dt
        }

        let firstLyric = lyrics.first?.time
        let lastLyric = lyrics.last?.time
        let extra = candidateDuration > 0 ? duration - candidateDuration : 0
        let officialLyrics = candidateDuration > 0 && extra > 8
            && (lastLyric == nil || lastLyric! <= candidateDuration + 3)
        let fileLyrics = firstLyric != nil && !officialLyrics
            && (candidateDuration == 0 || abs(extra) <= 8
                || (lastLyric != nil && lastLyric! > duration - 20))

        let maxStart = min(180.0, duration * 0.5)
        let minEnd = max(duration - 180.0, duration * 0.5)
        let startIndices = (0...n).filter { Double($0) * dt <= maxStart }
        let endIndices = (0...n).filter { Double($0) * dt >= minEnd }

        func startCost(_ s: Int) -> Double {
            var cost = 1.7 * prefixMusic[s]
            let w = min(n, s + 200)
            cost += 1.4 * (prefixNonMusic[w] - prefixNonMusic[s])
            cost += 0.25 * (prefixSilence[w] - prefixSilence[s])
            if let firstRun {
                if s < firstRun { cost += 0.45 * Double(firstRun - s) * dt }
                else { cost += 2.0 * Double(s - firstRun) * dt }
            }
            if fileLyrics, let firstLyric, Double(s) * dt > firstLyric - 0.5 {
                cost += 100 + (Double(s) * dt - firstLyric) * 10
            }
            return cost
        }
        func endCost(_ e: Int) -> Double {
            var cost = 1.7 * (prefixMusic[n] - prefixMusic[e])
            let w = max(0, e - 200)
            cost += 1.4 * (prefixNonMusic[e] - prefixNonMusic[w])
            cost += 0.25 * (prefixSilence[e] - prefixSilence[w])
            if let lastRun {
                if e > lastRun { cost += 0.45 * Double(e - lastRun) * dt }
                else { cost += 2.0 * Double(lastRun - e) * dt }
            }
            if fileLyrics, let lastLyric, Double(e) * dt < lastLyric + 1 {
                cost += 100 + (lastLyric - Double(e) * dt) * 10
            }
            return cost
        }

        let startCosts = startIndices.map { ($0, startCost($0)) }
        let endCosts = endIndices.map { ($0, endCost($0)) }
        let durationWeight: Double = candidateDuration > 0
            ? (extra > 8 ? 1.25 : (extra > 4 ? 0.7 : 0.18)) : 0

        var best: (cost: Double, start: Int, end: Int)? = nil
        for (s, sc) in startCosts {
            for (e, ec) in endCosts {
                guard e - s >= 100 else { continue }
                var cost = sc + ec
                if durationWeight > 0 {
                    cost += durationWeight * abs(Double(e - s) * dt - candidateDuration)
                }
                if officialLyrics, let lastLyric,
                   Double(e) * dt < Double(s) * dt + lastLyric + 0.5 {
                    cost += 100
                }
                if best == nil || cost < best!.cost {
                    best = (cost, s, e)
                }
            }
        }
        guard let best else { return none }

        var start = Double(best.start) * dt
        var end = Double(best.end) * dt

        // 安全マージン：開始は直前の無音の谷まで戻す（無ければ0.4秒戻す）、
        // 終了は0.6秒延ばして余韻を残す。歌い出し・歌い終わりを切らないため。
        if start > 0.5 {
            let lo = max(0, best.start - 10)
            var dip = best.start
            if best.start > lo {
                var minDB = Double.greatestFiniteMagnitude
                for i in lo...best.start where frames[i].rmsDB < minDB {
                    minDB = frames[i].rmsDB
                    dip = i
                }
            }
            if frames[dip].rmsDB < referenceDB - 35 {
                start = Double(dip) * dt
            } else {
                start = max(0, start - 0.4)
            }
        }
        if end < duration - 0.5 { end = min(duration, end + 0.6) }
        if start < 1.2 { start = 0 }
        if duration - end < 1.2 { end = duration }

        // 信頼度：本編検出・長さ一致・端のコントラスト・歌詞アンカー
        var confidence = 0.35
        if !effectiveRuns.isEmpty { confidence += 0.15 }
        if candidateDuration > 0 {
            let diff = abs((end - start) - candidateDuration)
            if diff < 4 { confidence += 0.20 } else if diff < 10 { confidence += 0.10 }
        }
        let si = min(n, Int(start / dt))
        let ei = min(n, Int(end / dt))
        if ei > si {
            let head = music[si..<min(n, si + 30)]
            let tail = music[max(si, ei - 30)..<ei]
            let inside = (head.reduce(0, +) + tail.reduce(0, +))
                / Double(max(1, head.count + tail.count))
            var cutSum = 0.0, cutCount = 0
            if si > 5 { cutSum += music[0..<si].reduce(0, +); cutCount += si }
            if ei < n - 5 { cutSum += music[ei..<n].reduce(0, +); cutCount += n - ei }
            if cutCount > 0 {
                confidence += 0.20 * clamp01((inside - cutSum / Double(cutCount)) / 0.6)
            } else {
                confidence += 0.10
            }
        }
        if firstLyric != nil { confidence += 0.10 }
        confidence = clamp01(confidence)

        let cut = start + (duration - end)
        guard cut > 1.0 else { return none }

        // 自信が低くて大きく切る場合は無音部分だけに留める（切りすぎ防止）
        if confidence < 0.45, cut > 8 {
            var firstActive = 0
            while firstActive < n - 5,
                  !(activity[firstActive..<(firstActive + 5)].allSatisfy { $0 > 0.5 }) {
                firstActive += 1
            }
            var lastActive = n - 1
            while lastActive > 5,
                  !(activity[(lastActive - 4)...lastActive].allSatisfy { $0 > 0.5 }) {
                lastActive -= 1
            }
            let safeStart = max(0, Double(firstActive) * dt - 0.3)
            let safeEnd = min(duration, Double(lastActive + 1) * dt + 0.5)
            if safeStart < start || safeEnd > end {
                return AutoTrimResult(
                    start: safeStart < 1.2 ? 0 : safeStart,
                    end: duration - safeEnd < 1.2 ? duration : safeEnd,
                    reason: "自動トリミング：判定が曖昧なので無音部分だけ（手動調整もできるよ）",
                    confidence: confidence,
                    lyricsShift: officialLyrics ? 0 : safeStart)
            }
        }

        // 理由の分類（切った区間の特徴から）
        func describe(_ range: Range<Int>) -> String {
            guard !range.isEmpty else { return "余分" }
            let actMean = activity[range].reduce(0, +) / Double(range.count)
            if actMean < 0.35 { return "無音" }
            let flatMean = frames[range].map(\.flatness).reduce(0, +) / Double(range.count)
            let zcrMean = frames[range].map(\.zeroCrossing).reduce(0, +) / Double(range.count)
            if flatMean > 0.35 || zcrMean > 0.25 { return "拍手・ノイズ" }
            return "会話・ロゴ等の余分"
        }
        var parts: [String] = []
        if start > 1.0 { parts.append("冒頭の\(describe(0..<si))") }
        if duration - end > 1.0 { parts.append("末尾の\(describe(ei..<n))") }
        let label = confidence >= 0.75 ? "高" : (confidence >= 0.55 ? "中" : "低")
        let reason = "自動トリミング：\(parts.joined(separator: "・"))"
            + "（約\(Int(cut.rounded()))秒カット・信頼度\(label)、手動調整もできるよ）"
        return AutoTrimResult(start: start, end: end, reason: reason,
                              confidence: confidence,
                              lyricsShift: officialLyrics ? 0 : start)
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
