import Foundation
import AVFoundation
import MediaToolbox

/// 音量ブースト／音量統一の設定とゲイン計算（2026-12-16設計）
/// - 設定ON：曲のラウドネス(LUFS)が分かれば目標LUFSへ揃える
///   ゲイン = clamp(目標 - 曲LUFS, -6, +8)dB。分からなければ固定+3dB。
/// - 設定OFF：0dB（素の音、リミッターも掛けない）
enum VolumeSettings {
    static let enabledKey = "volumeNormalizeEnabled"
    static let strengthKey = "volumeNormalizeStrength"   // 0弱 1標準 2強

    static var enabled: Bool {
        get {
            // 未設定時は既定ON
            UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
        }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static var strength: Int {
        get {
            let v = UserDefaults.standard.object(forKey: strengthKey) as? Int ?? 1
            return min(max(v, 0), 2)
        }
        set { UserDefaults.standard.set(min(max(newValue, 0), 2), forKey: strengthKey) }
    }

    /// 強さごとの目標ラウドネス（弱/標準/強）
    static var targetLUFS: Double {
        switch strength {
        case 0: return -13
        case 2: return -9
        default: return -11
        }
    }

    /// ラウドネス情報が無い曲への固定ブースト
    static let fallbackGainDB: Double = 3

    static func gainDB(loudnessLUFS: Double?) -> Double {
        guard enabled else { return 0 }
        guard let loudnessLUFS, loudnessLUFS.isFinite else { return fallbackGainDB }
        return min(max(targetLUFS - loudnessLUFS, -6), 8)
    }
}


/// 5バンドEQの設定（プリセット＋手動調整）。音量統一と共存し、
/// OFFの間はタップ側で素通しする。
enum EQSettings {
    static let frequencies: [Double] = [60, 230, 910, 3600, 14000]
    static let bandLabels = ["60Hz", "230Hz", "910Hz", "3.6kHz", "14kHz"]

    struct Preset: Identifiable, Hashable {
        var id: String { name }
        let name: String
        let gains: [Double]
    }
    static let presets: [Preset] = [
        Preset(name: "フラット", gains: [0, 0, 0, 0, 0]),
        Preset(name: "低音ブースト", gains: [6, 4, 0, 0, 0]),
        Preset(name: "高音ブースト", gains: [0, 0, 0, 3, 6]),
        Preset(name: "ボーカル", gains: [-2, 0, 4, 3, 0]),
        Preset(name: "ロック", gains: [5, 2, -1, 3, 5]),
        Preset(name: "やわらか", gains: [3, 2, 0, -2, -4]),
    ]

    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "eqEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "eqEnabled") }
    }
    static var presetName: String {
        get { UserDefaults.standard.string(forKey: "eqPresetName") ?? "フラット" }
        set { UserDefaults.standard.set(newValue, forKey: "eqPresetName") }
    }
    /// 各バンドのゲイン(dB, -12...+12)。未設定はフラット
    static var gainsDB: [Double] {
        get {
            let saved = UserDefaults.standard.array(forKey: "eqGainsDB") as? [Double] ?? []
            return (0..<5).map { i in
                i < saved.count ? min(max(saved[i], -12), 12) : 0
            }
        }
        set {
            let clamped = (0..<5).map { i in
                i < newValue.count ? min(max(newValue[i], -12), 12) : 0
            }
            UserDefaults.standard.set(clamped, forKey: "eqGainsDB")
        }
    }
    static var isFlat: Bool { gainsDB.allSatisfy { abs($0) < 0.01 } }
}

/// MTAudioProcessingTapの状態。リアルタイムスレッドのコールバックから
/// 触るため、ロックやアロケーションを避け単純なFloat値だけを持つ。
/// targetGain/enabledはメインスレッドから書き換え、コールバックは
/// 読むだけ（Float/Boolの読み書きは実用上アトミックに扱う）。
final class VolumeBoostState {
    /// 目標ゲイン（線形）。1.0 = 0dB
    var targetGain: Float = 1
    /// falseの間はリミッターも含め素通し（ゲインが1へ戻る間だけ例外）
    var enabled: Bool = true

    // 以下はコールバック側だけが触る
    fileprivate var currentGain: Float = 1
    fileprivate var limiterGain: Float = 1
    fileprivate var sampleRate: Float = 48000
    fileprivate var channels: Int = 2
    fileprivate var interleaved: Bool = false
    fileprivate var isFloat32: Bool = false

    func setTargetGainDB(_ db: Double, enabled: Bool) {
        self.enabled = enabled
        targetGain = Float(pow(10.0, db / 20.0))
    }

    // MARK: EQ（メインスレッドが書き、コールバックが読む単純な値だけ）
    var eqEnabled: Bool = false
    var eqGain0: Float = 0
    var eqGain1: Float = 0
    var eqGain2: Float = 0
    var eqGain3: Float = 0
    var eqGain4: Float = 0
    var eqVersion: Int = 0

    func setEQ(enabled: Bool, gainsDB: [Double]) {
        eqEnabled = enabled
        eqGain0 = Float(gainsDB.count > 0 ? gainsDB[0] : 0)
        eqGain1 = Float(gainsDB.count > 1 ? gainsDB[1] : 0)
        eqGain2 = Float(gainsDB.count > 2 ? gainsDB[2] : 0)
        eqGain3 = Float(gainsDB.count > 3 ? gainsDB[3] : 0)
        eqGain4 = Float(gainsDB.count > 4 ? gainsDB[4] : 0)
        eqVersion += 1
    }

    var eqActive: Bool {
        eqEnabled && (eqGain0 != 0 || eqGain1 != 0 || eqGain2 != 0
                      || eqGain3 != 0 || eqGain4 != 0)
    }

    // 以下はコールバック側だけが触る（係数5バンド×5、状態5バンド×2ch×4）
    fileprivate var eqAppliedVersion: Int = -1
    fileprivate var eqCoeffs: [Float] = [Float](repeating: 0, count: 25)
    fileprivate var eqState: [Float] = [Float](repeating: 0, count: 40)
}

/// AVPlayerItemのaudioMixに装着する音量タップ。
/// サンプルへ直接ゲインを掛けるので1.0超のブーストができる。
/// ゲインは約20msで平滑化し、ピーク-1dBFS上限のソフトリミッター
/// （エンベロープフォロワー、アタック即時・リリース約50ms）で音割れを防ぐ。
enum VolumeBoostTap {
    /// assetの音声トラックを読み、itemへタップを装着する。
    /// 再生開始を待たせないため非同期で呼び、装着が少し遅れても
    /// ゲイン平滑化で自然に上がる。
    static func attach(to item: AVPlayerItem, asset: AVURLAsset,
                       state: VolumeBoostState) async {
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio),
              let track = tracks.first else { return }
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: UnsafeMutableRawPointer(
                Unmanaged.passRetained(state).toOpaque()),
            init: tapInitCallback,
            finalize: tapFinalizeCallback,
            prepare: tapPrepareCallback,
            unprepare: tapUnprepareCallback,
            process: tapProcessCallback)
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        guard status == noErr, let tap else {
            Unmanaged.passUnretained(state).release()
            return
        }
        let params = AVMutableAudioMixInputParameters(track: track)
        params.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        item.audioMix = mix
    }
}

// MARK: - MTAudioProcessingTap callbacks（リアルタイムスレッド）

private let tapInitCallback: MTAudioProcessingTapInitCallback = { _, clientInfo, tapStorageOut in
    tapStorageOut.pointee = clientInfo
}

private let tapFinalizeCallback: MTAudioProcessingTapFinalizeCallback = { tap in
    let storage = MTAudioProcessingTapGetStorage(tap)
    Unmanaged<VolumeBoostState>.fromOpaque(storage).release()
}

private let tapPrepareCallback: MTAudioProcessingTapPrepareCallback = {
    tap, _, formatPtr in
    let state = Unmanaged<VolumeBoostState>
        .fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    let format = formatPtr.pointee
    state.sampleRate = Float(format.mSampleRate)
    state.channels = Int(format.mChannelsPerFrame)
    state.interleaved =
        format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
    state.isFloat32 =
        format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        && format.mBitsPerChannel == 32
    state.eqAppliedVersion = -1
    for i in state.eqState.indices { state.eqState[i] = 0 }
}

private let tapUnprepareCallback: MTAudioProcessingTapUnprepareCallback = { _ in }

private let tapProcessCallback: MTAudioProcessingTapProcessCallback = {
    tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
    let status = MTAudioProcessingTapGetSourceAudio(
        tap, numberFrames, bufferListInOut, flagsOut, nil, numberFramesOut)
    guard status == noErr else { return }
    let state = Unmanaged<VolumeBoostState>
        .fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    guard state.isFloat32 else { return }
    let frames = Int(numberFramesOut.pointee)
    let buffers = UnsafeMutableAudioBufferListPointer(bufferListInOut)
    guard frames > 0, buffers.count > 0 else { return }
    // 素通しで済む場合は何もしない（OFFかつゲインが戻り切っている）
    if !state.enabled, !state.eqActive, state.targetGain == 1,
       abs(state.currentGain - 1) < 0.0001 {
        state.currentGain = 1
        state.limiterGain = 1
        return
    }
    // EQ係数を必要時に再計算（設定変更・サンプルレート変更時だけ）
    if state.eqActive, state.eqAppliedVersion != state.eqVersion {
        updateEQCoefficients(state)
        state.eqAppliedVersion = state.eqVersion
    }
    let sr = max(state.sampleRate, 8000)
    // ゲイン平滑化（約20ms）とリミッターリリース（約50ms）の係数
    let gainStep = 1 - expf(-1 / (0.02 * sr))
    let releaseStep = 1 - expf(-1 / (0.05 * sr))
    let ceiling: Float = 0.8913   // -1dBFS
    for frame in 0..<frames {
        state.currentGain += (state.targetGain - state.currentGain) * gainStep
        // EQ（5バンドbiquad、最大2ch。3ch目以降は素通し）
        if state.eqActive {
            var channel = 0
            for buffer in buffers {
                guard let data = buffer.mData else { continue }
                let ptr = data.assumingMemoryBound(to: Float.self)
                let ch = Int(buffer.mNumberChannels)
                if state.interleaved {
                    for c in 0..<min(ch, 2) {
                        ptr[frame * ch + c] = applyEQ(
                            state, channel: c, sample: ptr[frame * ch + c])
                    }
                } else if channel < 2 {
                    ptr[frame] = applyEQ(state, channel: channel, sample: ptr[frame])
                }
                channel += ch
            }
        }
        // フレーム内のピーク（全チャンネル）
        var peak: Float = 0
        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            let ptr = data.assumingMemoryBound(to: Float.self)
            let ch = Int(buffer.mNumberChannels)
            if state.interleaved {
                for c in 0..<ch {
                    peak = max(peak, abs(ptr[frame * ch + c]))
                }
            } else {
                peak = max(peak, abs(ptr[frame]))
            }
        }
        // ソフトリミッター：アタック即時、リリース約50ms
        let gainedPeak = peak * state.currentGain
        var targetLimiter: Float = 1
        if (state.enabled || state.eqActive || state.currentGain > 1.001),
           gainedPeak > ceiling {
            targetLimiter = ceiling / gainedPeak
        }
        if targetLimiter < state.limiterGain {
            state.limiterGain = targetLimiter
        } else {
            state.limiterGain +=
                (targetLimiter - state.limiterGain) * releaseStep
        }
        let total = state.currentGain * state.limiterGain
        if total == 1 { continue }
        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            let ptr = data.assumingMemoryBound(to: Float.self)
            let ch = Int(buffer.mNumberChannels)
            if state.interleaved {
                for c in 0..<ch {
                    ptr[frame * ch + c] *= total
                }
            } else {
                ptr[frame] *= total
            }
        }
    }
}

// MARK: - EQ biquad（ピーキング、RBJ式）

/// 設定ゲインとサンプルレートから5バンド分の係数を計算する。
/// コールバック側でのみ、設定変更時にだけ呼ぶ。
private func updateEQCoefficients(_ state: VolumeBoostState) {
    let gains = [state.eqGain0, state.eqGain1, state.eqGain2,
                 state.eqGain3, state.eqGain4]
    let frequencies: [Float] = [60, 230, 910, 3600, 14000]
    let sr = max(state.sampleRate, 8000)
    let q: Float = 1.0
    for band in 0..<5 {
        let gainDB = gains[band]
        let base = band * 5
        if gainDB == 0 {
            state.eqCoeffs[base] = 1
            state.eqCoeffs[base + 1] = 0
            state.eqCoeffs[base + 2] = 0
            state.eqCoeffs[base + 3] = 0
            state.eqCoeffs[base + 4] = 0
            continue
        }
        let a = powf(10, gainDB / 40)
        let w = 2 * Float.pi * min(frequencies[band], sr * 0.45) / sr
        let alpha = sinf(w) / (2 * q)
        let cosW = cosf(w)
        let b0 = 1 + alpha * a
        let b1 = -2 * cosW
        let b2 = 1 - alpha * a
        let a0 = 1 + alpha / a
        let a1 = -2 * cosW
        let a2 = 1 - alpha / a
        state.eqCoeffs[base] = b0 / a0
        state.eqCoeffs[base + 1] = b1 / a0
        state.eqCoeffs[base + 2] = b2 / a0
        state.eqCoeffs[base + 3] = a1 / a0
        state.eqCoeffs[base + 4] = a2 / a0
    }
}

/// 1サンプルを5バンド直列に通す（Direct Form I）
private func applyEQ(_ state: VolumeBoostState, channel: Int, sample: Float) -> Float {
    var x = sample
    for band in 0..<5 {
        let c = band * 5
        let b0 = state.eqCoeffs[c]
        if b0 == 1, state.eqCoeffs[c + 1] == 0 { continue }
        let s = (band * 2 + channel) * 4
        let y = b0 * x
            + state.eqCoeffs[c + 1] * state.eqState[s]
            + state.eqCoeffs[c + 2] * state.eqState[s + 1]
            - state.eqCoeffs[c + 3] * state.eqState[s + 2]
            - state.eqCoeffs[c + 4] * state.eqState[s + 3]
        state.eqState[s + 1] = state.eqState[s]
        state.eqState[s] = x
        state.eqState[s + 3] = state.eqState[s + 2]
        state.eqState[s + 2] = y
        x = y
    }
    return x
}
