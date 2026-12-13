import Foundation
import AVFoundation
import MediaPlayer
import UIKit

@MainActor
final class PlayerManager: NSObject, ObservableObject {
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

    var onPlay: ((Track) -> Void)? = nil
    private var player: AVAudioPlayer?
    private var streamPlayer: AVPlayer?
    private var streamEndObserver: NSObjectProtocol?
    private var streamTask: Task<Void, Never>?
    private var timer: Timer?
    private var knownDuration: Double = 0   // YTM等の既知の曲長（ストリームの申告長は信用しない）
    private var endedHandledFor: UUID? = nil

    override init() {
        super.init()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        setupRemoteCommands()
    }

    func play(_ track: Track, in list: [Track]) {
        queue = list
        start(track)
    }

    private func start(_ track: Track) {
        current = track
        currentTime = 0
        duration = track.duration
        knownDuration = track.isStreaming ? track.duration : 0
        endedHandledFor = nil
        player?.stop()
        player = nil
        stopStream()
        streamError = nil
        streamQualityLabel = ""
        if track.isStreaming {
            isPlaying = true
            isBuffering = true
            streamTask = Task { await startStream(track) }
        } else if let name = track.fileName {
            let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(name)
            player = try? AVAudioPlayer(contentsOf: url)
            player?.delegate = self
            duration = player?.duration ?? track.duration
            player?.play()
            isPlaying = player != nil
        } else {
            isPlaying = true
        }
        startTimer()
        // 次曲のストリームを先読みして曲送りを即時に
        if let i = queue.firstIndex(of: track), i + 1 < queue.count,
           let nextID = queue[i + 1].streamVideoID {
            YouTubeService.prefetch(videoID: nextID)
        }
        if !track.isStreaming { onPlay?(track) }
        updateNowPlayingInfo()
    }

    /// YouTube Music / 試聴URLのストリーミング再生（AVPlayer、バックグラウンド対応）
    /// 最高音質（Opus含む）を試し、AVPlayerが再生できない場合はAACへ自動切替する。
    private func startStream(_ track: Track) async {
        do {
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
            } else {
                throw NSError(domain: "MyMusic", code: 4,
                              userInfo: [NSLocalizedDescriptionKey: "再生URLがありません"])
            }
            guard !Task.isCancelled, current?.id == track.id else { return }
            streamQualityLabel = primary?.label ?? ""
            var item = playStreamItem(url: primary?.url ?? directURL!)
            isPlaying = true
            if track.streamVideoID != nil { onPlay?(track) }
            updateNowPlayingInfo()

            // Opus/WebMがAVPlayerで開けない場合はAACへ切り替える（最大約8秒待つ）
            if let fallback {
                var waited = 0.0
                while waited < 4, !Task.isCancelled, current?.id == track.id {
                    if item.status == .failed { break }
                    if item.status == .readyToPlay,
                       (streamPlayer?.currentTime().seconds ?? 0) > 0.3 {
                        break   // 再生できている
                    }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    waited += 0.25
                }
                let playing = item.status == .readyToPlay
                    && (streamPlayer?.currentTime().seconds ?? 0) > 0.3
                if !playing, !Task.isCancelled, current?.id == track.id {
                    YouTubeService.opusPlaybackUnsupported = true
                    item = playStreamItem(url: fallback.url)
                    streamQualityLabel = fallback.label
                    isPlaying = true
                    updateNowPlayingInfo()
                }
            }
            Task { await enrichStreamingTrack(track) }
        } catch {
            guard current?.id == track.id else { return }
            isBuffering = false
            isPlaying = false
            streamError = "ストリーミング再生に失敗しました：\(error.localizedDescription)"
        }
    }

    @discardableResult
    private func playStreamItem(url: URL) -> AVPlayerItem {
        if let streamEndObserver {
            NotificationCenter.default.removeObserver(streamEndObserver)
            self.streamEndObserver = nil
        }
        let item = AVPlayerItem(url: url)
        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.automaticallyWaitsToMinimizeStalling = true
        streamPlayer = avPlayer
        streamEndObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleEnded() }
        }
        avPlayer.play()
        return item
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
        streamTask?.cancel()
        streamTask = nil
        streamPlayer?.pause()
        streamPlayer = nil
        if let streamEndObserver {
            NotificationCenter.default.removeObserver(streamEndObserver)
            self.streamEndObserver = nil
        }
        isBuffering = false
    }

    func toggle() {
        if let streamPlayer {
            if streamPlayer.timeControlStatus == .playing {
                streamPlayer.pause(); isPlaying = false
            } else {
                streamPlayer.play(); isPlaying = true
            }
        } else if let player {
            if player.isPlaying { player.pause() } else { player.play() }
            isPlaying = player.isPlaying
        } else {
            isPlaying.toggle()
        }
        updateNowPlayingInfo()
    }

    func seek(to time: Double) {
        let clamped = duration > 0 ? min(max(time, 0), duration) : max(time, 0)
        currentTime = clamped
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
            if let t = queue.randomElement() { start(t) }
            return
        }
        if let i = queue.firstIndex(of: current), i + 1 < queue.count {
            start(queue[i + 1])
        } else if repeatMode == 1, let first = queue.first {
            start(first)
        } else {
            isPlaying = false
        }
    }

    func previous() {
        if currentTime > 3 { seek(to: 0); return }
        guard let current, let i = queue.firstIndex(of: current), i > 0 else { seek(to: 0); return }
        start(queue[i - 1])
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        guard isPlaying else { return }
        if let streamPlayer {
            let t = streamPlayer.currentTime().seconds
            if t.isFinite { currentTime = t }
            isBuffering = streamPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate
            // YouTubeのm4aはAVPlayerが曲長を約2倍に申告することがある
            // （366日が10:48表示等）。既知の曲長がある場合はそちらを正とし、
            // 実終了時刻で次曲へ進める（長い無音の間を作らない）。
            if knownDuration > 0 {
                duration = knownDuration
                if t.isFinite, t >= knownDuration - 0.3 {
                    handleEnded()
                    return
                }
            } else if let itemDuration = streamPlayer.currentItem?.duration.seconds,
                      itemDuration.isFinite, itemDuration > 0 {
                duration = itemDuration
            }
        } else if let player {
            currentTime = player.currentTime
        } else {
            currentTime += 0.25
            if duration > 0, currentTime >= duration { handleEnded() }
        }
    }

    private func handleEnded() {
        // 終了通知とタイマー判定が重なっても二重に次曲へ進めない
        if let current, endedHandledFor == current.id { return }
        endedHandledFor = current?.id
        if repeatMode == 2, let current { start(current) } else { next() }
    }

    // MARK: - Lock screen / Control Center
    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in if self?.isPlaying == false { self?.toggle() } }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in if self?.isPlaying == true { self?.toggle() } }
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
    }
}

extension PlayerManager: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in handleEnded() }
    }
}
