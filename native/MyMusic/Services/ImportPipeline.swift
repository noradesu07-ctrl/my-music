import Foundation
import AVFoundation

/// 取り込みパイプライン：
/// 音源取得 → 候補検索 → ジャケット → 歌詞取得 → （トリミング）→ タグ埋め込み → ライブラリ登録
@MainActor
final class ImportPipeline: ObservableObject {
    enum Step: String {
        case idle = ""
        case fetchingInfo = "動画情報を取得中…"
        case downloading = "音声をダウンロード中…"
        case searchingCandidates = "候補を検索中…"
        case fetchingLyrics = "歌詞を取得中…"
        case trimming = "トリミング中…"
        case tagging = "タグを埋め込み中…"
        case done = "完了"
    }

    @Published var step: Step = .idle
    @Published var progress: Double = 0
    @Published var errorMessage: String? = nil
    @Published var candidates: [MetadataCandidate] = []
    @Published var pendingTrack: Track? = nil
    @Published var pendingFileURL: URL? = nil
    @Published var waveform: [Float] = []
    @Published var trimStart: Double = 0
    @Published var trimEnd: Double = 0

    var isBusy: Bool { step != .idle && step != .done }

    /// YouTubeリンク取り込み（候補選択・トリミングはUI側で確定）
    func startYouTube(urlString: String) async {
        errorMessage = nil
        guard let videoID = YouTubeService.videoID(from: urlString) else {
            errorMessage = "YouTubeのリンクとして読み取れませんでした"
            return
        }
        do {
            step = .fetchingInfo
            let info = try await YouTubeService.fetchInfo(videoID: videoID)
            step = .downloading
            let fileURL = try await YouTubeService.downloadAudio(videoID: videoID) { [weak self] p in
                Task { @MainActor in self?.progress = p }
            }
            let guess = MetadataService.guess(from: info.title)
            let artist = guess.artist.isEmpty ? info.author : guess.artist
            await prepare(fileURL: fileURL, title: guess.title, artist: artist,
                          sourceURL: urlString)
        } catch {
            step = .idle
            errorMessage = "取り込みに失敗しました：\(error.localizedDescription)"
        }
    }

    /// ファイル取り込み（コピー済みファイルに対して候補・歌詞を付ける）
    func startFile(fileURL: URL, title: String, artist: String) async {
        errorMessage = nil
        await prepare(fileURL: fileURL, title: title, artist: artist, sourceURL: nil)
    }

    private func prepare(fileURL: URL, title: String, artist: String, sourceURL: String?) async {
        let asset = AVURLAsset(url: fileURL)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        var track = Track(title: title, artist: artist,
                          fileName: fileURL.lastPathComponent,
                          duration: duration.isFinite ? duration : 0,
                          sourceURL: sourceURL,
                          hue: Double(abs(title.hashValue) % 100) / 100.0)
        pendingFileURL = fileURL

        step = .searchingCandidates
        candidates = (try? await MetadataService.search(title: title, artist: artist)) ?? []
        if let best = MetadataService.best(from: candidates, title: title,
                                           artist: artist, duration: track.duration) {
            apply(candidate: best, to: &track)
        }

        step = .fetchingLyrics
        let lyrics = await LyricsService.fetch(title: track.title, artist: track.artist,
                                               album: track.album, duration: track.duration)
        track.lyrics = lyrics.synced
        track.plainLyrics = lyrics.plain

        waveform = await AudioTools.waveformPeaks(url: fileURL)
        let suggestion = AudioTools.suggestTrim(peaks: waveform, duration: track.duration)
        trimStart = suggestion.start
        trimEnd = suggestion.end
        // 歌詞初行からリードイン提案（MV冒頭カット）
        if let first = track.lyrics.first, first.time > 3 {
            trimStart = max(0, min(trimStart, first.time - 1.0))
        }

        pendingTrack = track
        step = .done
    }

    func apply(candidate: MetadataCandidate, to track: inout Track) {
        track.title = candidate.title
        track.artist = candidate.artist
        track.album = candidate.album
        track.genre = candidate.genre
        track.year = candidate.year
        track.trackNumber = candidate.trackNumber
    }

    /// 候補を選び直して歌詞も取り直す
    func selectCandidate(_ candidate: MetadataCandidate) async {
        guard var track = pendingTrack else { return }
        apply(candidate: candidate, to: &track)
        pendingTrack = track
        step = .fetchingLyrics
        let lyrics = await LyricsService.fetch(title: track.title, artist: track.artist,
                                               album: track.album, duration: track.duration)
        track.lyrics = lyrics.synced
        track.plainLyrics = lyrics.plain
        pendingTrack = track
        step = .done
    }

    /// 確定：トリミング適用 → Documentsへ配置 → ジャケット保存 → タグ埋め込み
    func finalize(library: LibraryStore) async -> Track? {
        guard var track = pendingTrack, let source = pendingFileURL else { return nil }
        step = .trimming
        let documents = library.documentsURL
        let safeName = "\(track.artist) - \(track.title)"
            .replacingOccurrences(of: "/", with: "_")
        var dest = documents.appendingPathComponent(safeName + ".m4a")
        let needsTrim = trimStart > 0.5 || (track.duration > 0 && trimEnd < track.duration - 0.5)
        do {
            if needsTrim {
                try await AudioTools.exportTrimmed(source: source, start: trimStart,
                                                   end: trimEnd, to: dest)
                let shift = trimStart
                track.lyrics = track.lyrics.compactMap { line in
                    let t = line.time - shift
                    return t >= 0 ? LyricLine(id: line.id, time: t, text: line.text) : nil
                }
                track.duration = trimEnd - trimStart
            } else {
                let ext = source.pathExtension.isEmpty ? "m4a" : source.pathExtension
                dest = documents.appendingPathComponent(safeName + "." + ext)
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.copyItem(at: source, to: dest)
            }
        } catch {
            step = .idle
            errorMessage = "保存に失敗しました：\(error.localizedDescription)"
            return nil
        }
        track.fileName = dest.lastPathComponent

        step = .tagging
        // ジャケット保存
        if let candidate = candidates.first(where: { $0.title == track.title && $0.artist == track.artist })
            ?? candidates.first,
           let artURL = candidate.artworkURL,
           let data = await MetadataService.downloadArtwork(artURL) {
            track.artworkFileName = library.saveArtwork(data, for: track.id)
            try? TagWriter.writeMP3Tags(to: dest, track: track, artworkData: data)
        } else {
            try? TagWriter.writeMP3Tags(to: dest, track: track, artworkData: nil)
        }
        TagWriter.writeLRC(for: track, beside: dest)

        library.add(track)
        step = .done
        pendingTrack = nil
        pendingFileURL = nil
        return track
    }

    func reset() {
        step = .idle
        progress = 0
        candidates = []
        pendingTrack = nil
        pendingFileURL = nil
        waveform = []
        errorMessage = nil
    }
}
