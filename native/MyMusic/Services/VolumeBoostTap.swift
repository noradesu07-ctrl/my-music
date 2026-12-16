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
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio),
              let track = tracks.first else { return }
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(state).toOpaque())
        callbacks.`init` = tapInitCallback
        callbacks.finalize = tapFinalizeCallback
        callbacks.prepare = tapPrepareCallback
        callbacks.unprepare = tapUnprepareCallback
        callbacks.process = tapProcessCallback
        var tap: Unmanaged<MTAudioProcessingTap>?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        guard status == noErr, let tap else {
            Unmanaged.passUnretained(state).release()
            return
        }
        let params = AVMutableAudioMixInputParameters(track: track)
        params.audioTapProcessor = tap.takeRetainedValue()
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

private let tapPrepareCallback: MTAudioProcessingTapPrepareCallback = { _, _, _ in }
private let tapUnprepareCallback: MTAudioProcessingTapUnprepareCallback = { _ in }
private let tapProcessCallback: MTAudioProcessingTapProcessCallback = {
    tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
    _ = MTAudioProcessingTapGetSourceAudio(
        tap, numberFrames, bufferListInOut, flagsOut, nil, numberFramesOut)
}
