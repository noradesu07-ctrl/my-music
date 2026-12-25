import Foundation
import AVFoundation
import UIKit

/// 取り込みパイプライン：
/// 音源取得 → 候補検索 → ジャケット → 歌詞取得 → （トリミング）→ タグ埋め込み → ライブラリ登録
@MainActor
final class ImportPipeline: ObservableObject {
    /// 画面を離れても取り込みが続くよう共有インスタンスを使う
    static let shared = ImportPipeline()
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
    /// 確認シートの単一プレゼンター用トークン。pendingTrack設定後に明示的に要求する
    /// （pendingTrack変更時点ではisBusy=trueで、doneになっても再発火しない問題を回避）
    @Published var confirmToken: Int = 0
    /// 再生画面シートが開いている間はそちらが確認シートの担当（競合防止）
    @Published var playerSheetOpen: Bool = false
    func requestConfirm() {
        if pendingTrack != nil && !isBusy { confirmToken += 1 }
    }
    @Published var pendingFileURL: URL? = nil
    @Published var waveform: [Float] = []
    @Published var trimStart: Double = 0
    @Published var trimEnd: Double = 0
    @Published var lyricsSource: String = ""
    @Published var lyricsStatus: String = ""
    @Published var selectedCandidateID: Int? = nil
    @Published var queueRemaining: Int = 0
    @Published var autoAddedCount: Int = 0
    @Published var autoTrimReason: String = ""
    @Published var importQualityLabel: String = ""   // 例: AAC 128kbps
    @Published var compressionReport: String = ""   // MV自動トリミングの理由表示   // タグ・歌詞付きで候補選択なしに登録した曲数
    private var fileQueue: [URL] = []
    /// ファイル取り込みの高速読み込みか（false=通常。高速でも埋め込み/選択済みの
    /// ジャケット・タグ・歌詞は必ず取り込み、追加処理だけ省く）
    private var fileImportIncludeMetadata = true
    private var selectedLyricsURLs: [URL] = []
    private var fileImportTotalCount = 0
    private weak var library: LibraryStore? = nil
    private var originalTitle = ""
    private var originalArtist = ""
    private var embeddedArtwork: Data? = nil
    private var presetArtworkURL: URL? = nil
    private var pendingVideoID: String? = nil
    private var presetCandidateID: Int? = nil
    private var analysisFrames: [AudioFrame] = []
    private var autoTrimStart: Double = 0
    private var autoLyricsShift: Double = 0

    var isBusy: Bool { step != .idle && step != .done }

    /// ライブラリ追加（YouTube Musicから保存する）。
    /// 音源未解決の曲（日本のトップソング等）は先にYTMで探して紐付ける。
    /// YTMに無ければ最終フォールバックとしてSoundCloudから保存する（v0.54）。
    func startStreaming(_ track: Track) async {
        var track = track
        if track.streamVideoID == nil {
            if let songs = try? await YouTubeMusicService.searchSongs(
                query: "\(track.title) \(track.artist)"),
               let song = UnifiedSearch.bestMatch(
                in: songs, title: track.title, artist: track.artist,
                duration: track.duration,
                fields: { ($0.title, $0.artist, $0.duration) }) {
                track.streamVideoID = song.videoID
                if track.duration <= 0 { track.duration = song.duration }
            }
        }
        if let videoID = track.streamVideoID {
            await startYouTube(urlString: "https://www.youtube.com/watch?v=\(videoID)",
                               known: track)
            return
        }
        // SoundCloud最終フォールバック
        if track.soundCloudTrackID == nil,
           let hit = await SoundCloudService.searchAndMatch(
            title: track.title, artist: track.artist, duration: track.duration) {
            track.soundCloudTrackID = hit.id
            if track.duration <= 0 { track.duration = hit.duration }
            if track.artworkURLString == nil {
                track.artworkURLString = hit.artworkURLString
            }
        }
        guard let scID = track.soundCloudTrackID else {
            errorMessage = "この曲はYouTube MusicにもSoundCloudにもありません"
            return
        }
        await startSoundCloud(trackID: scID, known: track)
    }

    /// SoundCloudのHLSをm4aへ書き出して通常の取り込み経路（候補・歌詞・
    /// 確認シート）に乗せる。
    private func startSoundCloud(trackID: Int, known track: Track) async {
        errorMessage = nil
        ImportNotifications.requestPermission()
        var backgroundTask: UIBackgroundTaskIdentifier = .invalid
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "soundcloud-import") {
            if backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
                backgroundTask = .invalid
            }
        }
        defer {
            if backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
            }
        }
        do {
            step = .downloading
            progress = 0
            let hlsURL = try await SoundCloudService.resolvePlaybackURL(trackID: trackID)
            let documents = FileManager.default.urls(
                for: .documentDirectory, in: .userDomainMask)[0]
            let fileURL = documents.appendingPathComponent(
                "sc-\(trackID)-\(UUID().uuidString.prefix(8)).m4a")
            try await exportHLS(hlsURL, to: fileURL)
            progress = 1
            importQualityLabel = "SoundCloud AAC 96kbps"
            await prepare(fileURL: fileURL, title: track.title, artist: track.artist,
                          album: track.album,
                          sourceURL: "https://soundcloud.com/tracks/\(trackID)",
                          year: track.year,
                          artworkURL: track.artworkURLString.flatMap(URL.init(string:)),
                          usePresetTags: true,
                          skipAutoTrim: true,
                          genre: track.genre,
                          trackNumber: track.trackNumber,
                          presetCandidate: presetCandidate(from: track),
                          soundCloudTrackID: trackID)
            if let pending = pendingTrack {
                ImportNotifications.notifyDownloadReady(title: pending.title)
            }
        } catch {
            step = .idle
            errorMessage = "SoundCloudからの保存に失敗しました：\(error.localizedDescription)"
        }
    }

    /// HLS（aac_96k）をm4aファイルへ書き出す
    private func exportHLS(_ url: URL, to fileURL: URL) async throws {
        let asset = AVURLAsset(url: url)
        guard let session = AVAssetExportSession(
            asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw NSError(domain: "MyMusic", code: 7,
                          userInfo: [NSLocalizedDescriptionKey:
                            "この形式は保存できませんでした"])
        }
        session.outputURL = fileURL
        session.outputFileType = .m4a
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            session.exportAsynchronously {
                switch session.status {
                case .completed:
                    cont.resume()
                case .cancelled:
                    cont.resume(throwing: NSError(
                        domain: "MyMusic", code: 8,
                        userInfo: [NSLocalizedDescriptionKey: "保存がキャンセルされました"]))
                default:
                    cont.resume(throwing: session.error ?? NSError(
                        domain: "MyMusic", code: 9,
                        userInfo: [NSLocalizedDescriptionKey: "書き出しに失敗しました"]))
                }
            }
        }
    }

    /// iTunes JP検索候補をTrackから復元（タグ再検索なしで持ち回す）
    private func presetCandidate(from track: Track?) -> MetadataCandidate? {
        guard let track, let id = track.itunesTrackID else { return nil }
        return MetadataCandidate(
            trackId: id, title: track.title, artist: track.artist,
            album: track.album, genre: track.genre, year: track.year,
            trackNumber: track.trackNumber, duration: track.duration,
            artworkURL: nil)
    }

    /// YouTubeリンク取り込み（バックグラウンドダウンロード対応。
    /// 画面を離れても続き、候補選択の準備ができたら通知する）
    func startYouTube(urlString: String, known: Track? = nil) async {
        errorMessage = nil
        guard let videoID = YouTubeService.videoID(from: urlString) else {
            errorMessage = "YouTubeのリンクとして読み取れませんでした"
            return
        }
        ImportNotifications.requestPermission()
        // 候補検索・歌詞取得までバックグラウンドで完走できるよう猶予を確保
        var backgroundTask: UIBackgroundTaskIdentifier = .invalid
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "youtube-import") {
            if backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
                backgroundTask = .invalid
            }
        }
        defer {
            if backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
            }
        }
        do {
            // ダウンロード・公式タグ・公式歌詞を並行取得（直列待ちを無くす）
            step = .downloading
            progress = 0
            async let detailsTask = YouTubeMusicService.fetchDetails(videoID: videoID)
            async let lyricsTask = YouTubeMusicService.fetchLyrics(videoID: videoID)
            async let infoTask: YouTubeService.VideoInfo? =
                known == nil ? (try? await YouTubeService.fetchInfo(videoID: videoID)) : nil
            let downloaded = try await YouTubeService.downloadAudio(videoID: videoID) { [weak self] p in
                Task { @MainActor in self?.progress = p }
            }
            let details = await detailsTask
            let ytmLyrics = await lyricsTask
            let fileURL = downloaded.url
            importQualityLabel = downloaded.qualityLabel
            // タグはYouTube Music公式をそのまま使う（既知曲 > 公式詳細 > 推測）
            var title = known?.title ?? details?.title ?? ""
            var artist = known?.artist ?? details?.artist ?? ""
            var album = known?.album ?? details?.album ?? ""
            if title.isEmpty, let info = await infoTask {
                let guess = MetadataService.guess(from: info.title)
                title = guess.title
                if artist.isEmpty { artist = guess.artist.isEmpty ? info.author : guess.artist }
            }
            if album.isEmpty { album = details?.album ?? "" }
            let preset: (synced: [LyricLine], plain: String, source: String)? =
                ytmLyrics.flatMap { $0.isEmpty ? nil : ($0.synced, $0.plain, $0.source) }
            await prepare(fileURL: fileURL, title: title, artist: artist, album: album,
                          sourceURL: urlString, presetLyrics: preset,
                          year: known?.year ?? details?.year,
                          artworkURL: known?.artworkURLString.flatMap(URL.init(string:))
                              ?? details?.artworkURL,
                          videoID: videoID,
                          usePresetTags: known != nil || details != nil,
                          skipAutoTrim: false,
                          genre: known?.genre ?? "",
                          trackNumber: known?.trackNumber,
                          presetCandidate: presetCandidate(from: known),
                          loudnessLUFS: downloaded.loudnessLUFS)
            if let pending = pendingTrack {
                ImportNotifications.notifyDownloadReady(title: pending.title)
            }
        } catch {
            step = .idle
            errorMessage = "取り込みに失敗しました：\(error.localizedDescription)"
        }
    }

    /// ファイル取り込み（複数可。候補選択はせず全曲直接登録。
    /// 埋め込み/選択済みのジャケット・タグ・歌詞はどちらの選択でも必ず取り込む。
    /// includeMetadata=false（高速）では軽量化変換などの追加処理だけ省く）
    func startFiles(_ urls: [URL], library: LibraryStore,
                    includeMetadata: Bool = true,
                    lyricsURLs: [URL] = []) async {
        errorMessage = nil
        self.library = library
        fileImportIncludeMetadata = includeMetadata
        selectedLyricsURLs = lyricsURLs
        fileImportTotalCount = urls.count
        autoAddedCount = 0
        fileQueue = urls
        queueRemaining = urls.count
        await nextInQueue()
    }

    /// キューのファイルを順に直接登録する。確認待ちは発生しないので常にfalse
    @discardableResult
    func nextInQueue() async -> Bool {
        while !fileQueue.isEmpty {
            let url = fileQueue.removeFirst()
            queueRemaining = fileQueue.count
            if await prepareFile(url) {
                return true   // 候補選択画面で確認待ち
            }
            // 揃っていた曲は登録済み。次のファイルへ
        }
        queueRemaining = 0
        step = .idle
        return false
    }

    /// 1ファイルを埋め込みタグのまま直接登録する（候補選択なし）
    private func prepareFile(_ url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        var tagTitle = ""
        var tagArtist = ""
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
                case .commonKeyTitle: tagTitle = value
                case .commonKeyArtist: tagArtist = value
                case .commonKeyAlbumName: album = value
                default: break
                }
            }
        }
        // 埋め込み歌詞（MP3: SYLT/USLT、M4A: ©lyr等）と選択された歌詞ファイル。
        // 高速読み込みでも、入っているもの・選択されたものは必ず取り込む
        var embedded: (synced: [LyricLine], plain: String) =
            LyricsService.embeddedLyrics(fromFileAt: url)
        if embedded.synced.isEmpty, embedded.plain.isEmpty,
           let items = try? await asset.load(.metadata) {
            for item in items {
                let id = item.identifier?.rawValue.lowercased() ?? ""
                guard id.contains("lyr") || id.contains("uslt") else { continue }
                if let text = try? await item.load(.stringValue), !text.isEmpty {
                    let lines = LyricsService.parseLRC(text)
                    embedded = lines.isEmpty ? ([], text) : (lines, lines.map(\.text).joined(separator: "\n"))
                    break
                }
            }
        }
        // 歌詞ファイル：同名LRCを優先。1曲だけの取り込みで歌詞ファイルが
        // 1つ選択されていたら、名前が違ってもその曲の歌詞として取り込む
        var lrcCandidates = [url.deletingPathExtension().appendingPathExtension("lrc")]
        lrcCandidates += selectedLyricsURLs.filter {
            $0.deletingPathExtension().lastPathComponent
                == url.deletingPathExtension().lastPathComponent
        }
        if fileImportTotalCount == 1, selectedLyricsURLs.count == 1 {
            lrcCandidates += selectedLyricsURLs
        }
        var lrcLines: [LyricLine] = []
        for lrcURL in lrcCandidates where lrcLines.isEmpty {
            if let text = try? String(contentsOf: lrcURL, encoding: .utf8) {
                lrcLines = LyricsService.parseLRC(text)
            }
        }
        // ファイル取り込みでは候補選択はしない。
        // 埋め込み/選択済みのジャケット・タグ・歌詞はどちらの選択でも取り込み、
        // 高速選択では軽量化変換などの追加処理だけ省く。
        // （候補選択はストリーミングからのダウンロード時だけ）
        guard let library else { return false }
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let title = tagTitle.isEmpty
            ? url.deletingPathExtension().lastPathComponent : tagTitle
        let artist = tagArtist.isEmpty ? "不明なアーティスト" : tagArtist
        var track = Track(title: title, artist: artist, album: album,
                          fileName: url.lastPathComponent,
                          duration: duration.isFinite ? duration : 0)
        if !lrcLines.isEmpty {
            track.lyrics = lrcLines
            track.plainLyrics = lrcLines.map(\.text).joined(separator: "\n")
        } else {
            track.lyrics = embedded.synced
            track.plainLyrics = embedded.plain
        }
        if let artwork = embeddedArtwork, let image = UIImage(data: artwork) {
            track.hue = ArtworkColor.extract(image).hue
        }
        candidates = []
        selectedCandidateID = nil
        pendingTrack = track
        pendingFileURL = url
        trimStart = 0
        trimEnd = track.duration
        if await finalize(library: library, rewriteTags: false,
                          skipCompression: !fileImportIncludeMetadata,
                          keepOriginalFileName: !fileImportIncludeMetadata) != nil {
            autoAddedCount += 1
        }
        return false
    }

    private func prepare(fileURL: URL, title: String, artist: String, album: String = "",
                         sourceURL: String?,
                         presetLyrics: (synced: [LyricLine], plain: String, source: String)? = nil,
                         year: Int? = nil, artworkURL: URL? = nil,
                         videoID: String? = nil, usePresetTags: Bool = false, skipAutoTrim: Bool = false,
                         genre: String = "", trackNumber: Int? = nil,
                         presetCandidate: MetadataCandidate? = nil,
                         loudnessLUFS: Double? = nil,
                         soundCloudTrackID: Int? = nil) async {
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
        pendingVideoID = videoID
        presetArtworkURL = artworkURL
        presetCandidateID = presetCandidate?.trackId
        track.year = year
        track.genre = genre
        track.trackNumber = trackNumber
        track.artworkURLString = artworkURL?.absoluteString
        if let presetCandidate { track.itunesTrackID = presetCandidate.trackId }
        track.loudnessLUFS = loudnessLUFS
        track.soundCloudTrackID = soundCloudTrackID

        // 候補検索と歌詞取得を並行（解析はファイル確定後）
        step = .searchingCandidates
        // iTunes JP候補が持ち回されている場合は再検索しない
        // （別盤タグの混入防止＋高速化）。候補はその1件だけ表示する
        let searchTask: Task<[MetadataCandidate], Never>? = presetCandidate == nil
            ? Task { (try? await MetadataService.search(title: title, artist: artist)) ?? [] }
            : nil
        async let lyricsTask: FetchedLyrics? = presetLyrics == nil
            ? LyricsService.fetch(title: title, artist: artist, album: album,
                                  duration: track.duration) { _ in }
            : nil
        async let analysisTask = AudioTools.analyze(url: fileURL)
        if let presetCandidate {
            candidates = [presetCandidate]
        } else {
            candidates = await searchTask?.value ?? []
        }
        var candidateDuration: Double = 0
        if let best = MetadataService.best(from: candidates, title: title,
                                           artist: artist, duration: track.duration) {
            candidateDuration = best.duration
            if usePresetTags {
                // 検索結果（iTunes JP表記）のタグをそのまま保持。
                // 年・ジャンル・トラック番号だけ無ければ候補から補う
                selectedCandidateID = best.trackId
                if track.year == nil { track.year = best.year }
                if track.genre.isEmpty { track.genre = best.genre }
                if track.trackNumber == nil { track.trackNumber = best.trackNumber }
            } else {
                apply(candidate: best, to: &track)
                selectedCandidateID = best.trackId
            }
        }

        if let presetLyrics {
            track.lyrics = presetLyrics.synced
            track.plainLyrics = presetLyrics.plain
            lyricsSource = presetLyrics.source
            lyricsStatus = presetLyrics.synced.isEmpty
                ? "\(presetLyrics.source)・プレーン"
                : "\(presetLyrics.source)・時間付き\(presetLyrics.synced.count)行"
        } else if let fetched = await lyricsTask {
            track.lyrics = fetched.synced
            track.plainLyrics = fetched.plain
            lyricsSource = fetched.source
            lyricsStatus = fetched.isEmpty
                ? "全サービスで見つかりませんでした"
                : "\(fetched.source)・\(fetched.synced.isEmpty ? "プレーン" : "時間付き\(fetched.synced.count)行")"
        }

        let analysis = await analysisTask
        waveform = analysis.peaks
        analysisFrames = analysis.frames
        if skipAutoTrim {
            // トリミング不要と判定された音源は切らない
            trimStart = 0
            trimEnd = track.duration
            autoTrimStart = 0
            autoLyricsShift = 0
            autoTrimReason = "トリミングなし"
        } else {
            applyAutoTrim(duration: track.duration,
                          candidateDuration: candidateDuration,
                          lyrics: track.lyrics)
        }

        pendingTrack = track
        step = .done
        requestConfirm()
    }

    func apply(candidate: MetadataCandidate, to track: inout Track) {
        track.title = candidate.title
        track.artist = candidate.artist
        track.album = candidate.album
        track.genre = candidate.genre
        track.year = candidate.year
        track.trackNumber = candidate.trackNumber
    }

    /// MV自動トリミングを適用（手動調整は確認画面で可能）
    func applyAutoTrim(duration: Double, candidateDuration: Double, lyrics: [LyricLine]) {
        let result = AudioTools.autoTrim(frames: analysisFrames, peaks: waveform,
                                         duration: duration,
                                         candidateDuration: candidateDuration,
                                         lyrics: lyrics)
        trimStart = result.start
        trimEnd = result.end
        autoTrimReason = result.reason
        autoTrimStart = result.start
        autoLyricsShift = result.lyricsShift
    }

    /// 候補を選び直して歌詞も取り直す
    func selectCandidate(_ candidate: MetadataCandidate) async {
        guard var track = pendingTrack else { return }
        apply(candidate: candidate, to: &track)
        selectedCandidateID = candidate.trackId
        pendingTrack = track
        await fetchLyrics(into: &track)
        pendingTrack = track
        applyAutoTrim(duration: track.duration,
                      candidateDuration: candidate.duration,
                      lyrics: track.lyrics)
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
        if let videoID = pendingVideoID,
           let ytm = await YouTubeMusicService.fetchLyrics(videoID: videoID),
           !ytm.isEmpty, !ytm.synced.isEmpty {
            track.lyrics = ytm.synced
            track.plainLyrics = ytm.plain
            lyricsSource = ytm.source
            lyricsStatus = "\(ytm.source)・時間付き\(ytm.synced.count)行"
            return
        }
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
    func finalize(library: LibraryStore, rewriteTags: Bool = true,
                  skipCompression: Bool = false,
                  keepOriginalFileName: Bool = false) async -> Track? {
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
                // 公式音源タイミングの歌詞はシフト0、手動で開始を動かした分だけ補正
                let shift = autoLyricsShift + (trimStart - autoTrimStart)
                track.lyrics = track.lyrics.compactMap { line in
                    let t = line.time - shift
                    return t >= 0 ? LyricLine(id: line.id, time: t, text: line.text) : nil
                }
                track.duration = trimEnd - trimStart
            } else {
                let ext = source.pathExtension.isEmpty ? "m4a" : source.pathExtension
                dest = keepOriginalFileName
                    ? documents.appendingPathComponent(source.lastPathComponent)
                    : documents.appendingPathComponent(safeName + "." + ext)
                if dest.standardizedFileURL != source.standardizedFileURL {
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.copyItem(at: source, to: dest)
                }
            }
        } catch {
            step = .idle
            errorMessage = "保存に失敗しました：\(error.localizedDescription)"
            return nil
        }
        track.fileName = dest.lastPathComponent

        step = .tagging
        // ジャケット保存。持ち回し候補のままなら高解像度側（preset）を優先し、
        // 候補を選び直した場合はその候補のジャケットを使う
        var artworkData: Data? = nil
        let candidateArtURL = candidates
            .first(where: { $0.trackId == selectedCandidateID })?.artworkURL
        let artURLs: [URL] = (selectedCandidateID != nil
                              && selectedCandidateID != presetCandidateID)
            ? [candidateArtURL, presetArtworkURL].compactMap { $0 }
            : [presetArtworkURL, candidateArtURL].compactMap { $0 }
        for artURL in artURLs where artworkData == nil {
            artworkData = await MetadataService.downloadArtwork(artURL)
        }
        if artworkData == nil { artworkData = embeddedArtwork }
        if let artworkData {
            track.artworkFileName = library.saveArtwork(artworkData, for: track.id)
            if let image = UIImage(data: artworkData) {
                track.hue = ArtworkColor.extract(image).hue
            }
        }
        if rewriteTags {
            try? TagWriter.writeMP3Tags(to: dest, track: track, artworkData: artworkData)
        }
        // 軽量化：AAC 256kbpsへ自動変換（設定ON時、タグ・ジャケット・歌詞保持）
        compressionReport = ""
        if !skipCompression, AudioCompressor.compressOnImport,
           AudioCompressor.shouldCompress(url: dest, duration: track.duration) {
            step = .tagging
            let before = AudioCompressor.fileSize(dest)
            let temp = documents.appendingPathComponent(
                dest.deletingPathExtension().lastPathComponent + ".compressing.m4a")
            do {
                try await AudioCompressor.convert(source: dest, to: temp,
                                                  track: track, artworkData: artworkData)
                let after = AudioCompressor.fileSize(temp)
                if after > 0, after < before {
                    let compressed = dest.deletingPathExtension()
                        .appendingPathExtension("m4a")
                    if AudioCompressor.keepOriginal {
                        let originals = documents.appendingPathComponent("Originals", isDirectory: true)
                        try? FileManager.default.createDirectory(at: originals,
                                                                 withIntermediateDirectories: true)
                        let kept = originals.appendingPathComponent(dest.lastPathComponent)
                        try? FileManager.default.removeItem(at: kept)
                        try? FileManager.default.moveItem(at: dest, to: kept)
                    } else if dest.standardizedFileURL != compressed.standardizedFileURL {
                        try? FileManager.default.removeItem(at: dest)
                    }
                    try? FileManager.default.removeItem(at: compressed)
                    try FileManager.default.moveItem(at: temp, to: compressed)
                    dest = compressed
                    track.fileName = dest.lastPathComponent
                    compressionReport = "軽量化：\(AudioCompressor.formatSize(before)) → \(AudioCompressor.formatSize(after))"
                } else {
                    try? FileManager.default.removeItem(at: temp)
                }
            } catch {
                try? FileManager.default.removeItem(at: temp)
                compressionReport = "軽量化に失敗したので元のまま保存しました"
            }
        }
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
        autoTrimReason = ""
        importQualityLabel = ""
        analysisFrames = []
        autoTrimStart = 0
        autoLyricsShift = 0
        selectedCandidateID = nil
        fileQueue = []
        queueRemaining = 0
        embeddedArtwork = nil
        presetArtworkURL = nil
        presetCandidateID = nil
        pendingVideoID = nil
    }
}
