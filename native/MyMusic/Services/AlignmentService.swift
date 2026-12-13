import Foundation
import CoreML

/// 歌詞タイミング修正モジュール。
/// 本命は Demucs vocals-only CoreML + MMS-FA CoreML の逐次実行（個人利用、CC BY-NC）。
/// モデルはIPAに同梱せず初回ダウンロードする設計。現状はダウンロード基盤＋
/// 手動オフセット補正まで実装し、推論部はモデル配置後に有効化する。
protocol LyricsAligner {
    func align(audioURL: URL, lines: [LyricLine]) async throws -> [LyricLine]
}

enum AlignmentError: LocalizedError {
    case modelNotDownloaded
    case inferenceNotImplemented
    var errorDescription: String? {
        switch self {
        case .modelNotDownloaded: return "アライメントモデルが未ダウンロードです"
        case .inferenceNotImplemented: return "CoreML推論はモデル配置後に有効化されます"
        }
    }
}

final class CoreMLAligner: LyricsAligner {
    /// モデル配布先（確定後に設定。Demucs 33.5MB量子化 + MMS-FA int8 約300MB想定）
    static var demucsModelURL: URL? = nil
    static var mmsModelURL: URL? = nil

    private var modelsDirectory: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    var demucsModelPath: URL { modelsDirectory.appendingPathComponent("demucs-vocals.mlmodelc") }
    var mmsModelPath: URL { modelsDirectory.appendingPathComponent("mms-fa.mlmodelc") }
    var isModelReady: Bool {
        FileManager.default.fileExists(atPath: demucsModelPath.path)
            && FileManager.default.fileExists(atPath: mmsModelPath.path)
    }

    /// モデルダウンロード（URL未設定時はエラー）。進捗は0...1
    func downloadModels(progress: @escaping (Double) -> Void) async throws {
        guard let demucsURL = Self.demucsModelURL, let mmsURL = Self.mmsModelURL else {
            throw AlignmentError.modelNotDownloaded
        }
        for (index, pair) in [(demucsURL, demucsModelPath), (mmsURL, mmsModelPath)].enumerated() {
            let (temp, _) = try await URLSession.shared.download(from: pair.0)
            try? FileManager.default.removeItem(at: pair.1)
            try FileManager.default.moveItem(at: temp, to: pair.1)
            progress(Double(index + 1) / 2.0)
        }
    }

    func align(audioURL: URL, lines: [LyricLine]) async throws -> [LyricLine] {
        guard isModelReady else { throw AlignmentError.modelNotDownloaded }
        // TODO: Demucs分離 → 解放 → MMS-FA CTC Viterbi（<star>トークン付き）
        // ローマ字化は下記 romaji() を使用。モデル同時ロード禁止（4GB RAM対策）。
        throw AlignmentError.inferenceNotImplemented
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
