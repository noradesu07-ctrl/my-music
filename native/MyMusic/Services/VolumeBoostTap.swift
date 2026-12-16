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

enum VolumeBoostTap {
    static func attach(to item: AVPlayerItem, asset: AVURLAsset,
                       state: VolumeBoostState) async {}
}
