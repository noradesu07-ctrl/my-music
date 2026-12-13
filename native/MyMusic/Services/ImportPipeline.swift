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
    @Published var lyricsSource: String = ""
    @Published var lyricsStatus: String = ""
    @Published var selectedCandidateID: Int? = nil
    @Published var queueRemaining: Int = 0
    private var fileQueue: [URL] = []
    private var originalTitle = ""
    private var originalArtist = ""
    private var embeddedArtwork: Data? = nil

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

    /// ファイル取り込み（複数可。1曲ずつ候補選択→確認して登録）
    func startFiles(_ urls: [URL]) async {
        errorMessage = nil
        fileQueue = urls
        queueRemaining = urls.count
        await nextInQueue()
    }

    /// 次のファイルを候補選択画面へ。残りが無ければfalse
    func nextInQueue() async -> Bool {
        guard !fileQueue.isEmpty else { queueRemaining = 0; return false }
        let url = fileQueue.removeFirst()
        queueRemaining = fileQueue.count
        // 埋め込みメタデータ・同名LRCを読む
        let asset = AVURLAsset(url: url)
        var title = url.deletingPathExtension().lastPathComponent
        var artist = ""
        var album = ""
        embeddedArtwork = nil
        if let items = try? await asset.load(.commonMetadata) {
            for item in items {
                guard let key = item.commonKey else { continue }
                if key == .commonKeyArtwork {
                    embeddedArtwork = try? await item.load(.dataValue)
                    continue
                }
                guard let value = try? await item.load(.stringValue), !value.isEmpty else { continue }
                switch key {
                case .commonKeyTitle: title = value
                case .commonKeyArtist: artist = value
                case .commonKeyAlbumName: album = value
                default: break
                }
            }
        }
        if artist.isEmpty {
            let guess = MetadataService.guess(from: title)
            if !guess.artist.isEmpty { artist = guess.artist; title = guess.title }
        }
        if artist.isEmpty { artist = "不明なアーティスト" }
        await prepare(fileURL: url, title: title, artist: artist, album: album, sourceURL: nil)
        // 同名 .lrc があれば歌詞として優先
        let lrcURL = url.deletingPathExtension().appendingPathExtension("lrc")
        if var track = pendingTrack, track.lyrics.isEmpty,
           let text = try? String(contentsOf: lrcURL, encoding: .utf8) {
            let lines = LyricsService.parseLRC(text)
            if !lines.isEmpty {
                track.lyrics = lines
                track.plainLyrics = lines.map(\.text).joined(separator: "\n")
                pendingTrack = track
                lyricsSource = "同名LRCファイル"
                lyricsStatus = "同名LRCから\(lines.count)行"
            }
        }
        return true
    }

    private func prepare(fileURL: URL, title: String, artist: String, album: String = "", sourceURL: String?) async {
        let asset = AVURLAsset(url: fileURL)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        originalTitle = title
        originalArtist = artist
        selectedCandidateID = nil
        lyricsSource = ""
        lyricsStatus = ""
        var track = Track(title: title, artist: artist, album: album,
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
            selectedCandidateID = best.trackId
        }

        await fetchLyrics(into: &track)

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
        selectedCandidateID = candidate.trackId
        pendingTrack = track
        await fetchLyrics(into: &track)
        pendingTrack = track
        step = .done
    }

    /// 候補を使わず元のタイトル/アーティストに戻す（スキップ）
    func skipCandidate() async {
        guard var track = pendingTrack else { return }
        track.title = originalTitle
        track.artist = originalArtist
        selectedCandidateID = nil
        pendingTrack = track
        await fetchLyrics(into: &track)
        pendingTrack = track
        step = .done
    }

    /// 歌詞だけ再取得（全サービス順に試す）
    func refetchLyrics() async {
        guard var track = pendingTrack else { return }
        await fetchLyrics(into: &track)
        pendingTrack = track
        step = .done
    }

    private func fetchLyrics(into track: inout Track) async {
        step = .fetchingLyrics
        let lyrics = await LyricsService.fetch(title: track.title, artist: track.artist,
                                               album: track.album, duration: track.duration) { [weak self] status in
            Task { @MainActor in self?.lyricsStatus = status }
        }
        track.lyrics = lyrics.synced
        track.plainLyrics = lyrics.plain
        lyricsSource = lyrics.source
        lyricsStatus = lyrics.isEmpty
            ? "全サービスで見つかりませんでした"
            : "\(lyrics.source)・\(lyrics.synced.isEmpty ? "プレーン" : "時間付き\(lyrics.synced.count)行")"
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
        // ジャケット保存（選択候補 → 埋め込み の順）
        var artworkData: Data? = nil
        if let candidate = candidates.first(where: { $0.trackId == selectedCandidateID }),
           let artURL = candidate.artworkURL {
            artworkData = await MetadataService.downloadArtwork(artURL)
        }
        if artworkData == nil { artworkData = embeddedArtwork }
        if let artworkData {
            track.artworkFileName = library.saveArtwork(artworkData, for: track.id)
        }
        try? TagWriter.writeMP3Tags(to: dest, track: track, artworkData: artworkData)
        TagWriter.writeLRC(for: track, beside: dest)

        library.add(track)
        step = .done
        pendingTrack = nil
        pendingFileURL = nil
        selectedCandidateID = nil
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
        lyricsSource = ""
        lyricsStatus = ""
        selectedCandidateID = nil
        fileQueue = []
        queueRemaining = 0
        embeddedArtwork = nil
    }
}
