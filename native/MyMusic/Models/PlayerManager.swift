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
    @Published var repeatMode = 0   // 0 off, 1 all, 2 one

    var onPlay: ((Track) -> Void)? = nil
    private var player: AVAudioPlayer?
    private var timer: Timer?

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
        player?.stop()
        player = nil
        if let name = track.fileName {
            let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(name)
            player = try? AVAudioPlayer(contentsOf: url)
            player?.delegate = self
            duration = player?.duration ?? track.duration
            player?.play()
            isPlaying = player != nil
        } else {
            // デモ曲：音源なしで時間だけ進める
            isPlaying = true
        }
        startTimer()
        onPlay?(track)
        updateNowPlayingInfo()
    }

    func toggle() {
        if let player {
            if player.isPlaying { player.pause() } else { player.play() }
            isPlaying = player.isPlaying
        } else {
            isPlaying.toggle()
        }
        updateNowPlayingInfo()
    }

    func seek(to time: Double) {
        currentTime = time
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
        if let player {
            currentTime = player.currentTime
        } else {
            currentTime += 0.25
            if duration > 0, currentTime >= duration { handleEnded() }
        }
    }

    private func handleEnded() {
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
