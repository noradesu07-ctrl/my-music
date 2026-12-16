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
        #if false
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio),
              let track = tracks.first else { return }
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(state).toOpaque(),
            init: tapInit,
            finalize: tapFinalize,
            prepare: tapPrepare,
            unprepare: tapUnprepare,
            process: tapProcess)
        var tap: Unmanaged<MTAudioProcessingTap>?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        guard status == noErr, let tap else {
            // 生成失敗時はretainを戻す
            Unmanaged.passUnretained(state).release()
            return
        }
        let params = AVMutableAudioMixInputParameters(track: track)
        params.audioTapProcessor = tap.takeRetainedValue()
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        await MainActor.run { item.audioMix = mix }
        #endif
    }
}

// MARK: - MTAudioProcessingTap callbacks（リアルタイムスレッド）

private func tapInit(tap: MTAudioProcessingTap,
                     clientInfo: UnsafeMutableRawPointer?,
                     tapStorageOut: UnsafeMutablePointer<UnsafeMutableRawPointer?>) {
    tapStorageOut.pointee = clientInfo
}

private func tapFinalize(tap: MTAudioProcessingTap) {
    let storage = MTAudioProcessingTapGetStorage(tap)
    Unmanaged<VolumeBoostState>.fromOpaque(storage).release()
}

private func tapPrepare(tap: MTAudioProcessingTap,
                        maxFrames: CMItemCount,
                        processingFormat: UnsafePointer<AudioStreamBasicDescription>) {
    let state = Unmanaged<VolumeBoostState>.fromOpaque(
        MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    let format = processingFormat.pointee
    state.sampleRate = Float(format.mSampleRate > 0 ? format.mSampleRate : 48000)
    state.channels = max(1, Int(format.mChannelsPerFrame))
    state.interleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
    state.isFloat32 = format.mFormatID == kAudioFormatLinearPCM
        && (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        && format.mBitsPerChannel == 32
    state.currentGain = 1
    state.limiterGain = 1
}

private func tapUnprepare(tap: MTAudioProcessingTap) {}

private func tapProcess(tap: MTAudioProcessingTap,
                        numberFrames: CMItemCount,
                        flags: MTAudioProcessingTapFlags,
                        bufferListInOut: UnsafeMutablePointer<AudioBufferList>,
                        numberFramesOut: UnsafeMutablePointer<CMItemCount>,
                        flagsOut: UnsafeMutablePointer<MTAudioProcessingTapFlags>) {
    let status = MTAudioProcessingTapGetSourceAudio(
        tap, numberFrames, bufferListInOut, flagsOut, nil, numberFramesOut)
    guard status == noErr else { return }
    let state = Unmanaged<VolumeBoostState>.fromOpaque(
        MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    guard state.isFloat32 else { return }

    let target = state.targetGain
    // OFFでゲインも1へ戻り切っていれば完全な素通し
    if !state.enabled && abs(state.currentGain - 1) < 0.0005 {
        state.currentGain = 1
        state.limiterGain = 1
        return
    }

    let frames = Int(numberFramesOut.pointee)
    guard frames > 0 else { return }
    let buffers = UnsafeMutableAudioBufferListPointer(bufferListInOut)
    let channels = state.channels
    let ceiling: Float = 0.8913   // -1dBFS
    // 20ms平滑化 / リミッター・リリース50ms の係数
    let gainCoeff = 1 - expf(-1 / (0.020 * state.sampleRate))
    let releaseCoeff = 1 - expf(-1 / (0.050 * state.sampleRate))
    let limiterActive = state.enabled || state.currentGain > 1.001

    // リアルタイムスレッドなので配列確保はしない。バッファは直接引く
    guard buffers.count > 0, buffers[0].mData != nil else { return }
    let stride = state.interleaved ? channels : 1
    let channelCount = state.interleaved ? channels : buffers.count

    var current = state.currentGain
    var limiter = state.limiterGain
    for frame in 0..<frames {
        current += (target - current) * gainCoeff
        // 全チャンネルのピーク（ゲイン適用後）でリミッターを決める
        var peak: Float = 0
        for ch in 0..<channelCount {
            guard let data = buffers[state.interleaved ? 0 : ch].mData else { continue }
            let base = data.assumingMemoryBound(to: Float.self)
            let sample = base[frame * stride + (state.interleaved ? ch : 0)] * current
            let magnitude = abs(sample)
            if magnitude > peak { peak = magnitude }
        }
        if limiterActive {
            if peak * limiter > ceiling {
                limiter = ceiling / peak   // アタック即時
            } else {
                limiter += (1 - limiter) * releaseCoeff
                if limiter > 1 { limiter = 1 }
            }
        } else {
            limiter = 1
        }
        let total = current * limiter
        for ch in 0..<channelCount {
            guard let data = buffers[state.interleaved ? 0 : ch].mData else { continue }
            let base = data.assumingMemoryBound(to: Float.self)
            base[frame * stride + (state.interleaved ? ch : 0)] *= total
        }
    }
    state.currentGain = current
    state.limiterGain = limiter
}
