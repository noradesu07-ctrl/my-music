import Foundation
import CoreML
import AppleArchive
import System

/// 歌詞タイミング修正モジュール。
/// Demucs vocals-only CoreML + MMS-FA CoreML の逐次実行（個人利用）。
/// モデルはIPAに同梱せず、Hugging Faceから初回ダウンロードする。
/// - Demucs: tlfares/htdemucs-vocals-coreml（33.5MB、Apple Archive内に Vocals.mlmodelc、MIT）
/// - MMS-FA: matthewmorrone/MMS-ForcedAligner-CoreML（582MB zip内に .mlmodelc、CC BY-NC 4.0）
protocol LyricsAligner {
    func align(audioURL: URL, lines: [LyricLine]) async throws -> [LyricLine]
}

enum AlignmentError: LocalizedError {
    case modelNotDownloaded
    case inferenceNotImplemented
    case downloadFailed(String)
    case extractFailed(String)
    var errorDescription: String? {
        switch self {
        case .modelNotDownloaded: return "アライメントモデルが未ダウンロードです"
        case .inferenceNotImplemented: return "モデルは取得済みです。推論エンジンは次のバージョンで有効化されます"
        case .downloadFailed(let m): return "モデルのダウンロードに失敗しました：\(m)"
        case .extractFailed(let m): return "モデルの展開に失敗しました：\(m)"
        }
    }
}

final class CoreMLAligner: LyricsAligner {
    static let demucsArchiveURL = URL(string:
        "https://huggingface.co/tlfares/htdemucs-vocals-coreml/resolve/main/SingAlongModel.aar")!
    static let mmsZipURL = URL(string:
        "https://huggingface.co/matthewmorrone/MMS-ForcedAligner-CoreML/resolve/main/MMSForcedAligner.mlmodelc.zip")!
    // 進捗の重み付け用（実測サイズ）
    private static let demucsBytes: Double = 33_489_871
    private static let mmsBytes: Double = 582_253_277

    private var modelsDirectory: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    var demucsModelPath: URL { modelsDirectory.appendingPathComponent("Vocals.mlmodelc") }
    var mmsModelPath: URL { modelsDirectory.appendingPathComponent("MMSForcedAligner.mlmodelc") }
    var isModelReady: Bool {
        FileManager.default.fileExists(atPath: demucsModelPath.path)
            && FileManager.default.fileExists(atPath: mmsModelPath.path)
    }

    /// モデルをダウンロードして展開する。進捗0...1、状態文字列も通知
    func downloadModels(progress: @escaping (Double) -> Void,
                        status: @escaping (String) -> Void = { _ in }) async throws {
        let total = Self.demucsBytes + Self.mmsBytes
        let fm = FileManager.default

        if !fm.fileExists(atPath: demucsModelPath.path) {
            status("Demucs（ボーカル分離、約34MB）をダウンロード中…")
            let archive = modelsDirectory.appendingPathComponent("SingAlongModel.aar")
            do {
                _ = try await BackgroundDownloader.shared.download(
                    from: Self.demucsArchiveURL, to: archive) { p in
                    progress(Self.demucsBytes * p / total)
                }
            } catch {
                throw AlignmentError.downloadFailed(error.localizedDescription)
            }
            status("Demucsを展開中…")
            do {
                try Self.extractAppleArchive(archive, to: modelsDirectory)
            } catch {
                throw AlignmentError.extractFailed(error.localizedDescription)
            }
            try? fm.removeItem(at: archive)
            guard fm.fileExists(atPath: demucsModelPath.path) else {
                throw AlignmentError.extractFailed("Vocals.mlmodelcが見つかりませんでした")
            }
        }
        progress(Self.demucsBytes / total)

        if !fm.fileExists(atPath: mmsModelPath.path) {
            status("MMS-FA（歌詞アライメント、約582MB）をダウンロード中…")
            let zip = modelsDirectory.appendingPathComponent("MMSForcedAligner.mlmodelc.zip")
            do {
                _ = try await BackgroundDownloader.shared.download(
                    from: Self.mmsZipURL, to: zip) { p in
                    progress((Self.demucsBytes + Self.mmsBytes * p) / total)
                }
            } catch {
                throw AlignmentError.downloadFailed(error.localizedDescription)
            }
            status("MMS-FAを展開中…")
            do {
                try ZipExtractor.extract(zipURL: zip, to: modelsDirectory)
            } catch {
                throw AlignmentError.extractFailed(error.localizedDescription)
            }
            try? fm.removeItem(at: zip)
            guard fm.fileExists(atPath: mmsModelPath.path) else {
                throw AlignmentError.extractFailed("MMSForcedAligner.mlmodelcが見つかりませんでした")
            }
        }
        progress(1.0)
        status("モデルをダウンロードしました")
    }

    /// .aar（Apple Archive / LZFSE）を展開する
    private static func extractAppleArchive(_ archive: URL, to directory: URL) throws {
        guard let readStream = ArchiveByteStream.fileStream(
            path: FilePath(archive.path),
            mode: .readOnly,
            options: [],
            permissions: FilePermissions(rawValue: 0o644)) else {
            throw AlignmentError.extractFailed("アーカイブを開けませんでした")
        }
        defer { try? readStream.close() }
        guard let decompressStream = ArchiveByteStream.decompressionStream(
            readingFrom: readStream) else {
            throw AlignmentError.extractFailed("解凍ストリームを作れませんでした")
        }
        defer { try? decompressStream.close() }
        guard let decodeStream = ArchiveStream.decodeStream(
            readingFrom: decompressStream) else {
            throw AlignmentError.extractFailed("デコードストリームを作れませんでした")
        }
        defer { try? decodeStream.close() }
        guard let extractStream = ArchiveStream.extractStream(
            extractingTo: FilePath(directory.path),
            flags: [.ignoreOperationNotPermitted]) else {
            throw AlignmentError.extractFailed("展開ストリームを作れませんでした")
        }
        defer { try? extractStream.close() }
        _ = try ArchiveStream.process(readingFrom: decodeStream, writingTo: extractStream)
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
