import Foundation
import AVFoundation
import MediaPlayer
import UIKit

@MainActor
final class PlayerManager: NSObject, ObservableObject {
    /// App Intents / ディープリンクからも同じ実体を使う
    static let shared = PlayerManager()
    @Published var current: Track? = nil
    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var queue: [Track] = []
    @Published var shuffle = false
    @Published var isBuffering = false
    @Published var streamError: String? = nil
    @Published var streamQualityLabel: String = ""   // 例: Opus 約150kbps
    @Published var repeatMode = 0   // 0 off, 1 all, 2 one
    @Published var timingLog: String = ""   // タップ→音までの内訳（設定画面に表示）
    @Published var currentGainDB: Double = 0   // 現在の曲への音量ゲイン（設定画面表示用）
    private var tapAt = Date()
    private var timingParts: [String] = []
    private var firstSoundRecorded = false
    private func markTiming(_ label: String) {
        timingParts.append(String(format: "%@ %.2fs", label, Date().timeIntervalSince(tapAt)))
        timingLog = timingParts.joined(separator: " / ")
    }

    var onPlay: ((Track) -> Void)? = nil
    /// 再生終了/切替時に履歴記録用（曲, 聴いた秒数, 最後まで聴いたか）
    var onHistory: ((Track, Double, Bool) -> Void)? = nil
    /// Autoplay：キューが終わったら似た曲を続ける（既定ON）
    @Published var autoplayEnabled: Bool =
        UserDefaults.standard.object(forKey: "autoplayEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoplayEnabled, forKey: "autoplayEnabled") }
    }
    // スリープタイマー
    @Published var sleepEndDate: Date? = nil
    @Published var sleepAtTrackEnd = false
    @Published var sleepRemainingSeconds: Double? = nil
    // 履歴記録用：現在の曲で実際に聴いた秒数
    private var pendingHistoryTrack: Track? = nil
    private var listenedSeconds: Double = 0
    private var lastTickPosition: Double = 0
    private var autoplayFetchedFor: Set<UUID> = []
    private var autoplayFetching = false
    private var player: AVAudioPlayer?
    private var streamPlayer: AVPlayer?
    private var streamEndObserver: NSObjectProtocol?
    private var streamTask: Task<Void, Never>?
    private var timer: Timer?
    private var knownDuration: Double = 0   // YTM等の既知の曲長（ストリームの申告長は信用しない）
    private var endedHandledFor: UUID? = nil
    /// ユーザーが再生したい状態。isPlaying表示はプレイヤー実状態から同期する
    private var wantsPlay = false
    private var statusObservation: NSKeyValueObservation?
    private var watchdogTask: Task<Void, Never>?
    private var streamRetryCount = 0
    // クロスフェード（2系統プレイヤー）
    private var fadeOutPlayer: AVPlayer? = nil
    private var fadeOutAudioPlayer: AVAudioPlayer? = nil
    private var crossfadeTask: Task<Void, Never>? = nil
    private var crossfadeInVolume: Float = 1
    private var crossfadingFromID: UUID? = nil
    private var crossfadeStarting = false
    /// 音量タップの状態と、現在の曲のラウドネス（設定変更の即時反映用）
    private var volumeState: VolumeBoostState?
    private var currentLoudnessLUFS: Double?

    /// 設定と現在の曲のラウドネスからゲインを再計算してタップへ反映する。
    /// 設定画面からも呼ぶので、再生中の曲にもその場で効く。
    func refreshVolumeGain() {
        let db = VolumeSettings.gainDB(loudnessLUFS: currentLoudnessLUFS)
        currentGainDB = db
        volumeState?.setTargetGainDB(db, enabled: VolumeSettings.enabled)
        volumeState?.setEQ(enabled: EQSettings.enabled, gainsDB: EQSettings.gainsDB)
    }

    override init() {
        super.init()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        setupRemoteCommands()
    }

    func play(_ track: Track, in list: [Track]) {
        djMode = false
        queue = list
        start(track)
        if shuffle { maybeInjectSmartShuffle(seed: track) }
    }

    // MARK: - Smart Shuffle / Fewer repeats / AI DJ
    /// 直近に再生した曲ID（新しい順、最大30件）。Fewer repeatsの重み付け用
    private var recentTrackIDs: [UUID] = []
    private var smartShuffleInjectedFor: Set<UUID> = []
    /// AI DJモード（推薦シーケンス再生中）
    private(set) var djMode = false
    private var djReasons: [UUID: String] = [:]
    private var djTrackCount = 0
    private let speechSynthesizer = AVSpeechSynthesizer()

    /// シャッフル切替。ONにした時、Smart Shuffle有効なら関連曲を混ぜる
    func toggleShuffle() {
        shuffle.toggle()
        if shuffle, let current {
            maybeInjectSmartShuffle(seed: current)
        }
    }

    /// Smart Shuffle：キューの合間（約3曲に1曲）にYTM関連曲を差し込む。
    /// 既存曲の順序は変えない。オフライン/データセーバー時はしない。
    private func maybeInjectSmartShuffle(seed: Track) {
        guard AppSettings.smartShuffle, AppSettings.canFetchRecommendations,
              !smartShuffleInjectedFor.contains(seed.id), queue.count >= 2
        else { return }
        smartShuffleInjectedFor.insert(seed.id)
        let queueSnapshot = queue
        Task { @MainActor [weak self] in
            let related = await YouTubeMusicService.radioTracks(for: seed)
            guard let self, self.shuffle, AppSettings.smartShuffle,
                  self.queue == queueSnapshot || self.current?.id == seed.id
            else { return }
            let existingIDs = Set(self.queue.map(\.id))
            let existingTitles = Set(self.queue.map {
                $0.title.lowercased() + "\u{1}" + $0.artist.lowercased()
            })
            let fresh = related.filter { track in
                !existingIDs.contains(track.id)
                    && !existingTitles.contains(
                        track.title.lowercased() + "\u{1}" + track.artist.lowercased())
            }
            guard !fresh.isEmpty, let currentIndex = self.queue.firstIndex(
                where: { $0.id == self.current?.id }) else { return }
            // 現在曲より後ろへ、3曲おきに最大8曲差し込む
            var insertAt = currentIndex + 3
            var inserted = 0
            for track in fresh.prefix(8) {
                insertAt = min(insertAt, self.queue.count)
                self.queue.insert(track, at: insertAt)
                inserted += 1
                insertAt += 3
            }
            if inserted > 0 {
                self.showQueueMessage("Smart Shuffle：似た曲を\(inserted)曲混ぜたよ")
            }
        }
    }

    /// AI DJ開始：推薦シーケンスを再生し、曲間に日本語TTSコメントを入れる
    func startAIDJ(tracks: [Track], reasons: [UUID: String] = [:]) {
        guard let first = tracks.first else { return }
        queue = tracks
        djReasons = reasons
        djTrackCount = 0
        shuffle = false
        start(first)
        djMode = true
        speakDJComment(for: first, isFirst: true)
    }

    private func speakDJComment(for track: Track, isFirst: Bool) {
        guard AppSettings.aiDJ else { return }
        let reason = djReasons[track.id]
        let text: String
        if isFirst {
            text = "AI DJです。まずは\(track.artist)で「\(track.title)」からいきましょう。"
        } else if let reason {
            text = "次は\(track.artist)の「\(track.title)」。\(reason)。"
        } else {
            text = "続いて\(track.artist)の「\(track.title)」です。"
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "ja-JP")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        utterance.volume = 0.9
        speechSynthesizer.speak(utterance)
    }

    // MARK: - キュー操作（曲行スワイプ用）
    @Published var queueMessage: String? = nil
    private var queueMessageTask: Task<Void, Never>?

    /// キューの末尾に追加する。再生中でなければその曲から再生を始める。
    func addToQueue(_ track: Track) {
        guard current != nil, !queue.isEmpty else { play(track, in: [track]); return }
        queue.append(track)
        showQueueMessage("キューに追加したよ")
    }

    /// 現在の曲の次に挿入する（次に再生）。再生中でなければ再生を始める。
    func playNext(_ track: Track) {
        guard let current, let i = queue.firstIndex(of: current) else {
            play(track, in: [track]); return
        }
        queue.insert(track, at: i + 1)
        showQueueMessage("次に再生するよ")
    }

    // MARK: - キュー画面用操作
    /// 現在の曲より後ろ（次に再生される曲たち）
    var upcomingTracks: [Track] {
        guard let current, let i = queue.firstIndex(of: current) else { return queue }
        return Array(queue.dropFirst(i + 1))
    }

    func moveUpcoming(from source: IndexSet, to destination: Int) {
        guard let current, let i = queue.firstIndex(of: current) else { return }
        var upcoming = upcomingTracks
        upcoming.move(fromOffsets: source, toOffset: destination)
        queue = Array(queue.prefix(i + 1)) + upcoming
    }

    func removeUpcoming(atOffsets offsets: IndexSet) {
        guard let current, let i = queue.firstIndex(of: current) else { return }
        var upcoming = upcomingTracks
        upcoming.remove(atOffsets: offsets)
        queue = Array(queue.prefix(i + 1)) + upcoming
    }

    func playUpcoming(at index: Int) {
        let upcoming = upcomingTracks
        guard upcoming.indices.contains(index) else { return }
        start(upcoming[index])
    }

    func clearUpcoming() {
        guard let current, let i = queue.firstIndex(of: current) else { return }
        queue = Array(queue.prefix(i + 1))
        showQueueMessage("キューを空にしたよ")
    }

    // MARK: - 曲ラジオ / Autoplay
    /// 種曲を再生し、似た曲でキューを作る
    func startRadio(from track: Track) {
        djMode = false
        autoplayFetchedFor.insert(track.id)   // 種曲でのAutoplay先読みと二重にしない
        play(track, in: [track])
        showQueueMessage("曲ラジオを準備中…")
        Task { @MainActor [weak self] in
            let related = await YouTubeMusicService.radioTracks(for: track)
            guard let self, self.current?.id == track.id else { return }
            if related.isEmpty {
                self.showQueueMessage("ラジオの曲が見つからなかったよ")
                return
            }
            self.queue = [track] + Array(related.prefix(30))
            self.showQueueMessage("曲ラジオを開始したよ")
        }
    }

    /// キューの最後の曲を再生し始めたら、似た曲を先読みして末尾に足す。
    /// 曲が終わる頃にはキューが伸びているので、途切れず続く。
    private func maybePrefetchAutoplay(for track: Track) {
        guard autoplayEnabled, repeatMode == 0, !shuffle,
              let i = queue.firstIndex(of: track), i == queue.count - 1,
              !autoplayFetchedFor.contains(track.id) else { return }
        autoplayFetchedFor.insert(track.id)
        Task { @MainActor [weak self] in
            let related = await YouTubeMusicService.radioTracks(for: track)
            guard let self, self.autoplayEnabled,
                  self.current?.id == track.id, !related.isEmpty else { return }
            let existing = Set(self.queue.compactMap(\.streamVideoID))
            let fresh = related.filter { t in
                guard let vid = t.streamVideoID else { return true }
                return !existing.contains(vid)
            }
            self.queue.append(contentsOf: fresh.prefix(20))
        }
    }

    /// キュー終了時のAutoplay継続（先読みが間に合わなかった場合）
    private func continueWithAutoplay(from track: Track) {
        guard !autoplayFetching else { return }
        autoplayFetching = true
        wantsPlay = true
        isBuffering = true
        showQueueMessage("似た曲を続けているよ")
        Task { @MainActor [weak self] in
            let related = await YouTubeMusicService.radioTracks(for: track)
            guard let self else { return }
            self.autoplayFetching = false
            guard self.current?.id == track.id else { return }
            let existing = Set(self.queue.compactMap(\.streamVideoID))
            let fresh = related.filter { t in
                guard let vid = t.streamVideoID else { return true }
                return !existing.contains(vid)
            }
            guard let first = fresh.first else {
                self.isBuffering = false
                self.stopPlayback()
                return
            }
            self.queue.append(contentsOf: fresh.prefix(20))
            self.start(first)
        }
    }

    // MARK: - スリープタイマー
    func setSleepTimer(minutes: Int?) {
        if let minutes {
            sleepEndDate = Date().addingTimeInterval(Double(minutes) * 60)
            sleepRemainingSeconds = Double(minutes) * 60
            sleepAtTrackEnd = false
            showQueueMessage("スリープタイマー：\(minutes)分後に止まるよ")
        } else {
            sleepEndDate = nil
            sleepRemainingSeconds = nil
            sleepAtTrackEnd = false
            showQueueMessage("スリープタイマーを消したよ")
        }
    }

    func setSleepAtTrackEnd() {
        sleepEndDate = nil
        sleepRemainingSeconds = nil
        sleepAtTrackEnd = true
        showQueueMessage("この曲が終わったら止まるよ")
    }

    var sleepTimerActive: Bool { sleepEndDate != nil || sleepAtTrackEnd }

    private func fireSleepTimer() {
        sleepEndDate = nil
        sleepRemainingSeconds = nil
        sleepAtTrackEnd = false
        stopPlayback()
        showQueueMessage("スリープタイマーで止めたよ")
    }

    private func stopPlayback() {
        cancelCrossfade()
        wantsPlay = false
        isPlaying = false
        isBuffering = false
        streamPlayer?.pause()
        player?.pause()
        updateNowPlayingInfo()
    }

    // MARK: - 履歴記録
    private func finalizeHistory(completed: Bool) {
        guard let track = pendingHistoryTrack else { return }
        pendingHistoryTrack = nil
        let rate = track.duration > 0 ? listenedSeconds / track.duration : 0
        onHistory?(track, listenedSeconds, completed || rate >= 0.9)
        listenedSeconds = 0
    }

    private func accumulateListened(position: Double) {
        let delta = position - lastTickPosition
        if delta > 0, delta < 2 { listenedSeconds += delta }
        lastTickPosition = position
    }

    private func showQueueMessage(_ message: String) {
        queueMessage = message
        queueMessageTask?.cancel()
        queueMessageTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            self?.queueMessage = nil
        }
    }

    /// 再生エラーからの再試行：現在の曲を最初から取り直す
    func retryCurrent() {
        guard let current else { return }
        streamError = nil
        start(current)
    }

    /// ローカルファイルの実在URL。fileNameがあっても実ファイルが消えていればnil。
    private func localFileURL(for track: Track) -> URL? {
        guard let name = track.fileName else { return nil }
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 実質ストリーミング再生になるか。
    /// ダウンロード済みでも実ファイルが欠損していれば、音源IDがある限り
    /// ストリーミングへフォールバックする（ローカル再生で失敗させない保険）。
    private func isEffectivelyStreaming(_ track: Track) -> Bool {
        if track.isStreaming { return true }
        guard track.fileName != nil, localFileURL(for: track) == nil else { return false }
        return track.streamVideoID != nil || track.streamURLString != nil
            || track.qobuzTrackID != nil || track.spotifyURI != nil
    }

    private func start(_ track: Track) {
        if crossfadeStarting {
            crossfadeStarting = false
        } else {
            cancelCrossfade()
        }
        finalizeHistory(completed: false)
        recentTrackIDs.removeAll { $0 == track.id }
        recentTrackIDs.insert(track.id, at: 0)
        if recentTrackIDs.count > 30 {
            recentTrackIDs = Array(recentTrackIDs.prefix(30))
        }
        if djMode, AppSettings.aiDJ {
            djTrackCount += 1
            // 毎曲はうるさいので、数曲おきにだけ案内する
            if djTrackCount > 1, djTrackCount % 3 == 1 {
                speakDJComment(for: track, isFirst: false)
            }
        }
        pendingHistoryTrack = track
        listenedSeconds = 0
        lastTickPosition = 0
        tapAt = Date(); timingParts = []; firstSoundRecorded = false
        current = track
        currentTime = 0
        duration = track.duration
        let effectivelyStreaming = isEffectivelyStreaming(track)
        knownDuration = effectivelyStreaming ? track.duration : 0
        endedHandledFor = nil
        streamRetryCount = 0
        watchdogTask?.cancel(); watchdogTask = nil
        player?.stop()
        player = nil
        stopStream()
        streamError = nil
        streamQualityLabel = ""
        wantsPlay = true
        if AppSettings.offlineMode, effectivelyStreaming {
            isPlaying = false
            wantsPlay = false
            isBuffering = false
            streamError = "オフラインモード中はストリーミング再生できないよ（設定で切り替えられる）"
        } else if effectivelyStreaming {
            isPlaying = true
            isBuffering = true
            streamTask = Task { await startStream(track) }
        } else if let url = localFileURL(for: track) {
            // ローカルもAVPlayerに統一して音量タップを通す。
            // Opus/WebM等AVPlayerで開けない形式だけ従来のAVAudioPlayerへ
            let ext = url.pathExtension.lowercased()
            if ["mp3", "m4a", "aac", "wav", "flac", "alac", "mp4", "caf", "aiff", "aif"].contains(ext) {
                isPlaying = true
                playStreamItem(url: url, forwardBuffer: 1,
                               loudnessLUFS: track.loudnessLUFS)
                syncPlaybackState()
            } else {
                streamPlayer = nil   // toggle/seek/tickが旧ストリーム側を見ないように
                volumeState = nil
                currentLoudnessLUFS = track.loudnessLUFS
                currentGainDB = 0
                player = try? AVAudioPlayer(contentsOf: url)
                player?.volume = crossfadeInVolume
                player?.delegate = self
                duration = player?.duration ?? track.duration
                player?.play()
                isPlaying = player?.isPlaying ?? false
            }
        } else {
            isPlaying = false
            wantsPlay = false
            if track.fileName != nil {
                streamError = "曲のファイルが見つからないよ。もう一度取り込んでみて"
            }
        }
        startTimer()
        // 次曲のストリームを先読みして曲送りを即時に（データセーバー時はしない）
        // ダウンロード済みの次曲はローカル再生になるので先読みしない
        if !AppSettings.dataSaver,
           let i = queue.firstIndex(of: track), i + 1 < queue.count {
            let next = queue[i + 1]
            if isEffectivelyStreaming(next), let nextID = next.streamVideoID {
                YouTubeService.prefetch(videoID: nextID)
            }
            if isEffectivelyStreaming(next) && next.qobuzTrackID != nil {
                QobuzService.shared.prefetch(title: next.title, artist: next.artist,
                                             album: next.album, duration: next.duration,
                                             qobuzID: next.qobuzTrackID)
            }
        }
        if !effectivelyStreaming { onPlay?(track) }
        maybePrefetchAutoplay(for: track)
        updateNowPlayingInfo()
    }

    /// YouTube Music / 試聴URLのストリーミング再生（AVPlayer、バックグラウンド対応）
    /// 最高音質（Opus含む）を試し、AVPlayerが再生できない場合はAACへ自動切替する。
    private func startStream(_ originalTrack: Track) async {
        var track = originalTrack
        // Spotify取り込みで音源未解決の曲は、再生時にYTMで探して紐付ける
        if track.streamVideoID == nil, track.qobuzTrackID == nil,
           track.streamURLString == nil, track.spotifyURI != nil {
            if let songs = try? await YouTubeMusicService.searchSongs(
                query: "\(track.title) \(track.artist)"),
               let song = UnifiedSearch.bestMatch(
                in: songs, title: track.title, artist: track.artist,
                duration: track.duration,
                fields: { ($0.title, $0.artist, $0.duration) }) {
                track.streamVideoID = song.videoID
                if current?.id == track.id { current = track }
                LibraryStore.shared.update(track)
            }
        }
        do {
            // Qobuzロスレスを並行で探す。見つかればFLAC、駄目ならYTM（待ちは最大3秒）
            let skipQobuz = AppSettings.effectiveStreamingQuality == 0
            let qobuzTask = Task { @MainActor in
                if skipQobuz { return nil as QobuzService.StreamInfo? }
                return await QobuzService.shared.resolveForPlayback(
                    title: track.title, artist: track.artist, album: track.album,
                    duration: track.duration, qobuzID: track.qobuzTrackID)
            }
            let primary: YouTubeService.StreamChoice?
            let fallback: YouTubeService.StreamChoice?
            let directURL: URL?
            if let videoID = track.streamVideoID {
                let choices = try await YouTubeService.playbackChoices(videoID: videoID)
                primary = choices.primary
                fallback = choices.fallback
                directURL = nil
            } else if let string = track.streamURLString, let direct = URL(string: string) {
                primary = nil
                fallback = nil
                directURL = direct
            } else if track.qobuzTrackID != nil {
                primary = nil
                fallback = nil
                directURL = nil
            } else {
                throw NSError(domain: "MyMusic", code: 4,
                              userInfo: [NSLocalizedDescriptionKey: "再生URLがありません"])
            }
            guard !Task.isCancelled, current?.id == track.id else { return }
            markTiming(primary != nil ? "YTM抽出" : "抽出")
            // レース方式：Qobuzがタップから1.2秒以内に用意できればFLAC優先。
            // 間に合わなければYTMで即鳴らし、後からFLACが来たら位置を保って
            // 切り替える。以前はYTM抽出の「後」に最大3秒待っていたのが主犯。
            let qobuzOnly = track.qobuzTrackID != nil && track.streamVideoID == nil && directURL == nil
            let remaining = qobuzOnly ? 20 : max(0.05, 0.7 - Date().timeIntervalSince(tapAt))
            let qobuz = await Self.withTimeout(seconds: remaining) { await qobuzTask.value }
            guard !Task.isCancelled, current?.id == track.id else { return }
            if qobuz != nil { markTiming("Qobuz解決") }
            var playedQobuz = false
            // Qobuzで鳴らす場合も、同じ曲のYTMラウドネスがあれば音量統一に使う
            let loudness = primary?.loudnessLUFS ?? track.loudnessLUFS
            if let qobuz {
                playedQobuz = true
                streamQualityLabel = qobuz.label
                playStreamItem(url: qobuz.url, userAgent: nil, forwardBuffer: 1,
                               loudnessLUFS: loudness)
            } else if let url = primary?.url ?? directURL {
                streamQualityLabel = primary?.label ?? ""
                playStreamItem(url: url, userAgent: primary?.userAgent, forwardBuffer: 1,
                               loudnessLUFS: loudness)
                // FLACアップグレード（開始を遅らせない）
                Task { @MainActor [weak self] in
                    guard let q = await qobuzTask.value, let self,
                          self.current?.id == track.id, self.wantsPlay,
                          Date().timeIntervalSince(self.tapAt) < 10 else { return }
                    let pos = self.streamPlayer?.currentTime().seconds ?? 0
                    guard pos.isFinite, pos < 10 else { return }
                    self.markTiming("FLAC切替")
                    self.streamQualityLabel = q.label
                    let item = self.playStreamItem(url: q.url, userAgent: nil, forwardBuffer: 1,
                                                   loudnessLUFS: loudness)
                    if pos > 0.3 {
                        await self.streamPlayer?.seek(to: CMTime(seconds: pos, preferredTimescale: 600))
                    }
                    _ = item
                    self.startWatchdog(track: track, primary: primary, directURL: directURL,
                                       playedQobuz: true)
                    self.updateNowPlayingInfo()
                }
            } else {
                throw NSError(domain: "MyMusic", code: 5,
                              userInfo: [NSLocalizedDescriptionKey: "Qobuzで再生できませんでした：\(QobuzService.shared.lastError.isEmpty ? "応答なし/タイムアウト" : QobuzService.shared.lastError)"])
            }
            if track.streamVideoID != nil { onPlay?(track) }
            startWatchdog(track: track, primary: primary, directURL: directURL,
                          playedQobuz: playedQobuz)
            syncPlaybackState()
            updateNowPlayingInfo()
            Task { await enrichStreamingTrack(track) }
        } catch {
            guard current?.id == track.id else { return }
            isBuffering = false
            isPlaying = false
            wantsPlay = false
            streamError = "ストリーミング再生に失敗しました：\(error.localizedDescription)"
        }
    }


    /// 0:00のまま止まる事故対策：2.5秒進まなければ別経路で再試行する。
    /// Qobuzで止まればYTM AACへ、YTMで止まればキャッシュを捨てて
    /// 新規URLを取り直す。それでも駄目ならエラーを表示する。
    private func startWatchdog(track: Track, primary: YouTubeService.StreamChoice?,
                               directURL: URL?, playedQobuz: Bool) {
        watchdogTask?.cancel()
        let item = streamPlayer?.currentItem
        watchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self, !Task.isCancelled, self.current?.id == track.id,
                  self.wantsPlay, self.streamPlayer?.currentItem === item else { return }
            let t = self.streamPlayer?.currentTime().seconds ?? 0
            let failed = item?.status == .failed
            guard failed || !t.isFinite || t < 0.2 else { return }
            if playedQobuz, let url = primary?.url ?? directURL {
                self.streamQualityLabel = primary?.label ?? ""
                self.playStreamItem(url: url, userAgent: primary?.userAgent, forwardBuffer: 1,
                                    loudnessLUFS: primary?.loudnessLUFS ?? track.loudnessLUFS)
                self.startWatchdog(track: track, primary: primary, directURL: directURL,
                                   playedQobuz: false)
                return
            }
            if self.streamRetryCount < 1, let videoID = track.streamVideoID {
                self.streamRetryCount += 1
                do {
                    let fresh = try await YouTubeService.freshPlaybackChoices(videoID: videoID)
                    guard self.current?.id == track.id, self.wantsPlay else { return }
                    self.streamQualityLabel = fresh.primary.label
                    self.playStreamItem(url: fresh.primary.url,
                                        userAgent: fresh.primary.userAgent, forwardBuffer: 1,
                                        loudnessLUFS: fresh.primary.loudnessLUFS ?? track.loudnessLUFS)
                    self.startWatchdog(track: track, primary: fresh.primary,
                                       directURL: nil, playedQobuz: false)
                    return
                } catch {
                    self.streamError = "ストリーミング再生に失敗しました：\(error.localizedDescription)"
                }
            } else {
                let detail = item?.error?.localizedDescription ?? "再生が開始しませんでした"
                self.streamError = "ストリーミング再生に失敗しました：\(detail)"
            }
            self.isBuffering = false
            self.isPlaying = false
            self.wantsPlay = false
        }
    }

    @discardableResult
    private func playStreamItem(url: URL, userAgent: String? = nil, forwardBuffer: Double = 3,
                                loudnessLUFS: Double? = nil) -> AVPlayerItem {
        if let streamEndObserver {
            NotificationCenter.default.removeObserver(streamEndObserver)
            self.streamEndObserver = nil
        }
        statusObservation?.invalidate()
        statusObservation = nil
        var options: [String: Any] = [:]
        if let userAgent {
            options["AVURLAssetHTTPHeaderFieldsKey"] = ["User-Agent": userAgent]
        }
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)
        // 音量タップ装着は非同期（音声トラック読込で再生開始を待たせない）。
        // 装着が少し遅れてもゲイン平滑化で自然に上がる
        currentLoudnessLUFS = loudnessLUFS
        let state = VolumeBoostState()
        volumeState = state
        refreshVolumeGain()
        Task { await VolumeBoostTap.attach(to: item, asset: asset, state: state) }
        // 小さい先読みで即再生（大きいバッファ待ちを作らない）
        item.preferredForwardBufferDuration = forwardBuffer
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        // AVPlayerを使い回す（毎回新規生成の初期化コストを避ける）
        let avPlayer = streamPlayer ?? AVPlayer()
        avPlayer.volume = crossfadeInVolume
        avPlayer.replaceCurrentItem(with: item)
        avPlayer.automaticallyWaitsToMinimizeStalling = false
        streamPlayer = avPlayer
        // 実状態の変化を即UIへ（ボタン表示の正はプレイヤー側）
        statusObservation = avPlayer.observe(\.timeControlStatus,
                                             options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.syncPlaybackState() }
        }
        streamEndObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleEnded() }
        }
        if wantsPlay {
            avPlayer.playImmediately(atRate: 1.0)
        }
        return item
    }

    /// isPlaying / isBuffering をプレイヤーの実状態から同期する（唯一の正）。
    /// 再生中またはバッファ待ち（＝止める操作ができる状態）はpauseアイコン、
    /// 実際に止まっていればplayアイコンになる。
    private func syncPlaybackState() {
        if let streamPlayer {
            switch streamPlayer.timeControlStatus {
            case .playing:
                isPlaying = true; isBuffering = false
            case .waitingToPlayAtSpecifiedRate:
                isPlaying = wantsPlay; isBuffering = wantsPlay
            case .paused:
                isPlaying = false; isBuffering = false
            @unknown default:
                isPlaying = streamPlayer.rate > 0
            }
        } else if let player {
            isPlaying = player.isPlaying
            isBuffering = false
        }
    }

    /// 制限時間内に終わらなければnil（裏のタスクは走り続けるが結果は捨てる）
    private static func withTimeout<T: Sendable>(seconds: Double,
                                                  _ work: @escaping @Sendable () async -> T?) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await work() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// ストリーミング曲のジャケット保存＋歌詞取得（並行。
    /// 歌詞はYouTube Music公式（時間付き）優先、無ければ既存チェーン）
    private func enrichStreamingTrack(_ track: Track) async {
        async let artworkData: Data? = {
            guard let string = track.artworkURLString, let url = URL(string: string)
            else { return nil }
            return await MetadataService.downloadArtwork(url)
        }()
        async let ytmLyrics: FetchedLyrics? = {
            guard let videoID = track.streamVideoID else { return nil }
            return await YouTubeMusicService.fetchLyrics(videoID: videoID)
        }()
        var updated = track
        if let data = await artworkData, let image = UIImage(data: data) {
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Artwork", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let name = track.id.uuidString + ".jpg"
            if (try? data.write(to: dir.appendingPathComponent(name))) != nil {
                updated.artworkFileName = name
                updated.hue = ArtworkColor.extract(image).hue
            }
        }
        if current?.id == track.id { current = updated; updateNowPlayingInfo() }
        if let ytm = await ytmLyrics, !ytm.isEmpty {
            guard current?.id == track.id else { return }
            updated.lyrics = ytm.synced
            updated.plainLyrics = ytm.plain
            if let currentArtwork = current?.artworkFileName {
                updated.artworkFileName = currentArtwork
            }
            current = updated
            queue = queue.map { $0.id == updated.id ? updated : $0 }
            if !ytm.synced.isEmpty { return }
            // プレーンのみなら裏で時間付きを探し、見つかれば差し替える
        }
        let lyrics = await LyricsService.fetch(title: track.title, artist: track.artist,
                                               album: track.album, duration: track.duration) { _ in }
        guard current?.id == track.id, !lyrics.isEmpty else { return }
        updated.lyrics = lyrics.synced
        updated.plainLyrics = lyrics.plain
        if let currentArtwork = current?.artworkFileName {
            updated.artworkFileName = currentArtwork
        }
        current = updated
        queue = queue.map { $0.id == updated.id ? updated : $0 }
    }

    private func stopStream() {
        watchdogTask?.cancel(); watchdogTask = nil
        streamTask?.cancel()
        streamTask = nil
        streamPlayer?.pause()
        streamPlayer?.replaceCurrentItem(with: nil) // 本体は使い回す
        statusObservation?.invalidate()
        statusObservation = nil
        if let streamEndObserver {
            NotificationCenter.default.removeObserver(streamEndObserver)
            self.streamEndObserver = nil
        }
        isBuffering = false
    }

    func toggle() {
        wantsPlay.toggle()
        if !wantsPlay { cancelCrossfade() }
        if let streamPlayer {
            if wantsPlay {
                streamPlayer.playImmediately(atRate: 1.0)
            } else {
                streamPlayer.pause()
            }
        } else if let player {
            if wantsPlay { player.play() } else { player.pause() }
        }
        // 抽出中（streamPlayer未生成）でもwantsPlayだけ切り替わり、
        // 生成時にその状態で開始する
        syncPlaybackState()
        if streamPlayer == nil, player == nil,
           let current, isEffectivelyStreaming(current) {
            isPlaying = wantsPlay
            isBuffering = wantsPlay
        }
        updateNowPlayingInfo()
    }

    func seek(to time: Double) {
        let clamped = duration > 0 ? min(max(time, 0), duration) : max(time, 0)
        currentTime = clamped
        lastTickPosition = clamped
        let time = clamped
        if let streamPlayer {
            streamPlayer.seek(to: CMTime(seconds: time, preferredTimescale: 600))
        }
        player?.currentTime = time
        updateNowPlayingInfo()
    }

    func next() {
        guard let current, !queue.isEmpty else { return }
        if shuffle {
            if let t = pickShuffled(excluding: current) { start(t) }
            return
        }
        if let i = queue.firstIndex(of: current), i + 1 < queue.count {
            start(queue[i + 1])
        } else if repeatMode == 1, let first = queue.first {
            start(first)
        } else if autoplayEnabled {
            continueWithAutoplay(from: current)
        } else {
            stopPlayback()
        }
    }

    /// シャッフルの次曲選択。Fewer repeats有効時は直近再生した曲の
    /// 重みを下げ、同じ曲ばかり続かないようにする。
    private func pickShuffled(excluding current: Track) -> Track? {
        let candidates = queue.filter { $0.id != current.id }
        guard !candidates.isEmpty else { return queue.first }
        guard AppSettings.fewerRepeats else { return candidates.randomElement() }
        var weights: [Double] = []
        for track in candidates {
            if let position = recentTrackIDs.firstIndex(of: track.id) {
                // 直近ほど強く避ける（直前=約1/12、10曲前=約1/2）
                weights.append(1.0 / (1.0 + 11.0 * pow(0.75, Double(position))))
            } else {
                weights.append(1.0)
            }
        }
        let total = weights.reduce(0, +)
        var roll = Double.random(in: 0..<total)
        for (index, weight) in weights.enumerated() {
            roll -= weight
            if roll <= 0 { return candidates[index] }
        }
        return candidates.last
    }

    func previous(forceTrack: Bool = false) {
        if !forceTrack, currentTime > 3 { seek(to: 0); return }
        guard let current, let i = queue.firstIndex(of: current), i > 0 else { seek(to: 0); return }
        start(queue[i - 1])
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        syncPlaybackState()
        if let sleepEndDate {
            let remaining = sleepEndDate.timeIntervalSinceNow
            sleepRemainingSeconds = max(remaining, 0)
            if remaining <= 0 {
                fireSleepTimer()
                return
            }
        }
        if let streamPlayer {
            // ローカルファイルがAVPlayerで開けなかったら従来経路へ一度だけ逃がす
            if let current, !current.isStreaming, let name = current.fileName,
               streamPlayer.currentItem?.status == .failed, player == nil {
                let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent(name)
                if let fallback = try? AVAudioPlayer(contentsOf: url) {
                    streamPlayer.pause()
                    streamPlayer.replaceCurrentItem(with: nil)
                    self.streamPlayer = nil
                    volumeState = nil
                    currentGainDB = 0
                    player = fallback
                    fallback.delegate = self
                    duration = fallback.duration
                    if wantsPlay { fallback.play() }
                    syncPlaybackState()
                    return
                }
            }
            let t = streamPlayer.currentTime().seconds
            if t.isFinite {
                currentTime = t
                if wantsPlay { accumulateListened(position: t) }
            }
            if !firstSoundRecorded, t.isFinite, t > 0.05, wantsPlay {
                firstSoundRecorded = true
                markTiming("音開始")
            }
            // YouTubeのm4aはAVPlayerが曲長を約2倍に申告することがある
            // （366日が10:48表示等）。既知の曲長がある場合はそちらを正とし、
            // 実終了時刻で次曲へ進める（長い無音の間を作らない）。
            let tickTrackID = current?.id
            maybeStartCrossfade(position: t)
            // クロスフェードで曲が切り替わったら、このtickの残りは旧曲の値なので捨てる
            if current?.id != tickTrackID { return }
            maybeGaplessPrefetch(position: t)
            if knownDuration > 0 {
                duration = knownDuration
                if wantsPlay, t.isFinite, t >= knownDuration - 0.3 {
                    handleEnded()
                    return
                }
            } else if let itemDuration = streamPlayer.currentItem?.duration.seconds,
                      itemDuration.isFinite, itemDuration > 0 {
                duration = itemDuration
            }
        } else if let player {
            currentTime = player.currentTime
            if wantsPlay { accumulateListened(position: player.currentTime) }
            let tickPosition = player.currentTime
            maybeStartCrossfade(position: tickPosition)
            maybeGaplessPrefetch(position: tickPosition)
        } else if wantsPlay {
            currentTime += 0.5
            if duration > 0, currentTime >= duration { handleEnded() }
        }
    }

    private func handleEnded() {
        // 終了通知とタイマー判定が重なっても二重に次曲へ進めない
        if let current, endedHandledFor == current.id { return }
        endedHandledFor = current?.id
        finalizeHistory(completed: true)
        if sleepAtTrackEnd {
            fireSleepTimer()
            return
        }
        if repeatMode == 2, let current { start(current) } else { next() }
    }

    // MARK: - Lock screen / Control Center
    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in if self?.wantsPlay == false { self?.toggle() } }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in if self?.wantsPlay == true { self?.toggle() } }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(to: event.positionTime) }
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        guard let current else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: current.title,
            MPMediaItemPropertyArtist: current.artist,
            MPMediaItemPropertyAlbumTitle: current.album,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let name = current.artworkFileName {
            let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Artwork").appendingPathComponent(name)
            if let image = UIImage(contentsOfFile: url.path) {
                info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        LiveActivityManager.shared.update(
            title: current.title, artist: current.artist,
            isPlaying: isPlaying, position: currentTime, duration: duration)
    }

    // MARK: - クロスフェード / ギャップレス
    /// 次に再生される曲（クロスフェード・ギャップレス先読み用）。
    /// Autoplay継続は対象外（曲が決まっていないため）。
    private func deterministicNextTrack() -> Track? {
        guard let current, !queue.isEmpty else { return nil }
        if shuffle { return pickShuffled(excluding: current) }
        if let i = queue.firstIndex(of: current), i + 1 < queue.count {
            return queue[i + 1]
        }
        if repeatMode == 1 { return queue.first }
        return nil
    }

    /// ギャップレス：終わり際にもう一度次曲を温める（先読みは曲開始時にも実施）。
    /// クロスフェード有効時はそちらが次曲を先に鳴らすので何もしない。
    private var gaplessPrefetchedFor: UUID? = nil
    private func maybeGaplessPrefetch(position: Double) {
        guard AppSettings.gapless, AppSettings.crossfadeSeconds <= 0,
              wantsPlay, duration > 0, let current,
              gaplessPrefetchedFor != current.id else { return }
        let remaining = duration - position
        guard remaining > 0, remaining <= 3 else { return }
        guard let next = deterministicNextTrack(), next.id != current.id else { return }
        gaplessPrefetchedFor = current.id
        if isEffectivelyStreaming(next), let nextID = next.streamVideoID {
            YouTubeService.prefetch(videoID: nextID)
        }
        if isEffectivelyStreaming(next), next.qobuzTrackID != nil, !AppSettings.dataSaver {
            QobuzService.shared.prefetch(title: next.title, artist: next.artist,
                                         album: next.album, duration: next.duration,
                                         qobuzID: next.qobuzTrackID)
        }
    }

    /// 曲の終わり際（設定秒数前）に次曲を別プレイヤーで鳴らし始め、
    /// 音量を交差させる。手動の曲送りでは使わない。
    private func maybeStartCrossfade(position: Double) {
        let seconds = AppSettings.crossfadeSeconds
        guard seconds > 0, wantsPlay, repeatMode != 2, !sleepAtTrackEnd,
              duration > 10, let current,
              crossfadingFromID != current.id else { return }
        let remaining = duration - position
        guard remaining <= seconds, remaining > 0.4 else { return }
        guard let next = deterministicNextTrack(), next.id != current.id else { return }

        crossfadingFromID = current.id
        // 現在のプレイヤーをフェードアウト側へ切り離す。
        // start()内のstopStreamが触らないよう、先に参照を移す
        fadeOutPlayer = streamPlayer
        streamPlayer = nil
        statusObservation?.invalidate()
        statusObservation = nil
        if let streamEndObserver {
            NotificationCenter.default.removeObserver(streamEndObserver)
            self.streamEndObserver = nil
        }
        fadeOutAudioPlayer = player
        fadeOutAudioPlayer?.delegate = nil
        player = nil
        crossfadeInVolume = 0
        crossfadeStarting = true
        start(next)

        let total = remaining
        crossfadeTask?.cancel()
        crossfadeTask = Task { @MainActor [weak self] in
            let steps = 25
            for step in 1...steps {
                try? await Task.sleep(
                    nanoseconds: UInt64(total / Double(steps) * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                let progress = Float(step) / Float(steps)
                self.fadeOutPlayer?.volume = 1 - progress
                self.fadeOutAudioPlayer?.volume = 1 - progress
                self.crossfadeInVolume = progress
                self.streamPlayer?.volume = progress
                self.player?.volume = progress
            }
            guard let self else { return }
            self.fadeOutPlayer?.pause()
            self.fadeOutPlayer?.replaceCurrentItem(with: nil)
            self.fadeOutPlayer = nil
            self.fadeOutAudioPlayer?.stop()
            self.fadeOutAudioPlayer = nil
            self.crossfadeInVolume = 1
            self.streamPlayer?.volume = 1
            self.player?.volume = 1
            self.crossfadingFromID = nil
        }
    }

    /// クロスフェードを打ち切り、音量を通常へ戻す
    private func cancelCrossfade() {
        crossfadeTask?.cancel()
        crossfadeTask = nil
        fadeOutPlayer?.pause()
        fadeOutPlayer?.replaceCurrentItem(with: nil)
        fadeOutPlayer = nil
        fadeOutAudioPlayer?.stop()
        fadeOutAudioPlayer = nil
        crossfadeInVolume = 1
        streamPlayer?.volume = 1
        player?.volume = 1
        crossfadingFromID = nil
    }
}

extension PlayerManager: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in handleEnded() }
    }
}
