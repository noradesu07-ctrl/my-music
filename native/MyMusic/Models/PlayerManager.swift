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
    @Published var diagnosticLog: String = ""   // 診断履歴（直近30行、設定画面に表示）
    private var diagnosticLines: [String] = []
    /// 状態値の要約。割り込みまわりの順序問題を実機ログで切り分けるため
    /// 全診断行に付ける（v0.50）
    private var diagnosticState: String {
        " [wants=\(wantsPlay) intr=\(isInterrupted) was=\(wasPlayingBeforeInterruption) done=\(interruptionResumeDone)]"
    }
    func noteDiagnostic(_ message: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        diagnosticLines.append("\(f.string(from: Date())) \(message)\(diagnosticState)")
        if diagnosticLines.count > 30 {
            diagnosticLines.removeFirst(diagnosticLines.count - 30)
        }
        diagnosticLog = diagnosticLines.joined(separator: "\n")
    }
    @Published var currentGainDB: Double = 0   // 現在の曲への音量ゲイン（設定画面表示用）
    private var tapAt = Date()
    private var timingParts: [String] = []
    private var firstSoundRecorded = false
    private var lyricsTimingRecorded = false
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
    // 音声割り込み（電話/Siri/他アプリ）と出力先変更の監視
    private var audioSessionObservers: [NSObjectProtocol] = []
    private var wasPlayingBeforeInterruption = false
    private var isInterrupted = false
    /// interruption .endedとsecondary audio hint .endの両方が来ても
    /// 再開処理を二重に走らせないための冪等フラグ
    private var interruptionResumeDone = false
    /// 他アプリ再生時にiOSが送るリモート一時停止の記録（v0.47）。
    /// pauseCommandでwantsPlay=falseになった直後に割り込みが始まると
    /// 「再生していなかった」と誤判定するため、時刻と再生中だったかを残す
    private var remotePauseAt: Date?
    private var remotePauseWasPlaying = false
    /// 割り込み終了通知が来ない場合の見張り（v0.48）。他アプリが
    /// セッションを手放さないとinterruption .ended自体が来ないことが
    /// ある（YouTube PiPを×で閉じた場合等）ため、割り込み中は
    /// isOtherAudioPlaying等を定期確認し、音が止んだら自前で再開する
    private var interruptionWatchTask: Task<Void, Never>?
    /// 無音キープアライブ（v0.49）。割り込み中は音が流れていないと
    /// iOSにアプリを凍結され、見張りTask自体が止まる。mixWithOthersで
    /// 無音ループを流して凍結を防ぎ、他アプリが止んだらカテゴリを
    /// 通常に戻してsetActive(true)で主導権を奪って再開する
    private var keepAlivePlayer: AVAudioPlayer?
    /// 通常カテゴリでセッション有効化済みか（正常化ログの重複防止用）
    private var sessionActivatedForPlayback = false
    // ストール（再生中なのに位置が進まない）検知・復旧
    private var stallLastPosition: Double = 0
    private var stallLastAdvanceAt = Date()
    private var stallRecoveryStage = 0
    private var stallRecoveryInFlight = false
    private var stallPosition: Double = 0
    // スピナー表示判定用：位置が実際に進んでいるかをtickで見る。
    // プレイヤー内部が「バッファ待ち」でも音が鳴って位置が進んでいれば
    // 読み込み中表示は出さない（v0.42でスピナーが消えない不具合の対策）
    private var displayLastPosition: Double = -1
    private var lastPositionAdvanceAt = Date.distantPast
    private var lastWaitingReasonLogged: String? = nil
    private var positionRecentlyAdvanced: Bool {
        Date().timeIntervalSince(lastPositionAdvanceAt) < 1.2
    }
    // 開始直後の裏処理は独立タスクに分ける（歌詞がジャケット待ちや
    // 次曲先読みに引きずられないように）。曲切替で全てキャンセルする
    private var lyricsTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var nextPrefetchTask: Task<Void, Never>?
    private var autoplayPrefetchTask: Task<Void, Never>?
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
        // OFFの間はタップを装着しない。再生中にONへ切り替えたらここで装着する
        if Self.volumeTapNeeded, !tapAttached,
           let item = currentStreamItem, let asset = currentStreamAsset,
           let state = volumeState {
            tapAttached = true
            Task { await VolumeBoostTap.attach(to: item, asset: asset, state: state) }
        }
    }

    /// 音量統一かEQが有効な時だけ音量タップが要る
    private static var volumeTapNeeded: Bool {
        VolumeSettings.enabled || (EQSettings.enabled && !EQSettings.isFlat)
    }
    private var currentStreamItem: AVPlayerItem?
    private var currentStreamAsset: AVURLAsset?
    private var tapAttached = false

    override init() {
        super.init()
        // カテゴリ設定のみ。有効化は再生開始時（activateForPlayback）に
        // 遅延する。起動しただけで他アプリの音を止めない（v0.50）
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        setupRemoteCommands()
        setupAudioSessionObservers()
    }

    // MARK: - 音声割り込み・出力先変更
    /// 電話/Siri/他アプリの割り込みが終わったら、割り込み前に再生中だった
    /// 場合は自動で再開する。イヤホンが抜けたら一時停止する（標準動作）。
    /// YouTube等の動画アプリは前面にある間セッションを握り続け、
    /// interruption .endedが来ないことがあるため、「他のアプリの音が
    /// 止んだ」secondary audio hintも聞いて二重に再開を試みる（v0.46）。
    private func setupAudioSessionObservers() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        audioSessionObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session, queue: .main) { [weak self] note in
            Task { @MainActor in self?.handleInterruption(note) }
        })
        audioSessionObservers.append(center.addObserver(
            forName: AVAudioSession.silenceSecondaryAudioHintNotification,
            object: session, queue: .main) { [weak self] note in
            Task { @MainActor in self?.handleSecondaryAudioHint(note) }
        })
        audioSessionObservers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session, queue: .main) { [weak self] note in
            Task { @MainActor in self?.handleRouteChange(note) }
        })
        // 前面に戻ったときにも見張り確認を1回行う（v0.48）
        audioSessionObservers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.checkInterruptionWatchOnce() }
        })
    }

    /// 他アプリの音が止んでいるか。hintは相手がセッションを保持している
    /// 間trueのままになり奪取に到達しない疑いがあるため判定に使わず、
    /// isOtherAudioPlayingのみで見る（hintはログに残す。v0.50）
    private var otherAudioIsQuiet: Bool {
        !AVAudioSession.sharedInstance().isOtherAudioPlaying
    }

    /// セッション正常化の唯一の入口（v0.50）。キープアライブ停止→
    /// カテゴリ通常（.playback、mixなし）→setActive(true)。
    /// mixableのままだとNow Playing所有者になれないため、全再生入口が
    /// 必ずここを通る。成否は診断ログに残す（通常状態からの再有効化は
    /// ログを汚さないよう省略）。
    @discardableResult
    private func activateForPlayback(reason: String) -> Bool {
        let session = AVAudioSession.sharedInstance()
        let wasMixable = session.categoryOptions.contains(.mixWithOthers)
            || keepAlivePlayer != nil
        stopKeepAliveIfNeeded()
        do {
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
            if wasMixable || !sessionActivatedForPlayback {
                noteDiagnostic("セッション正常化成功（\(reason)）")
            }
            sessionActivatedForPlayback = true
            return true
        } catch {
            sessionActivatedForPlayback = false
            noteDiagnostic("セッション正常化失敗（\(reason)）：\(error.localizedDescription)")
            return false
        }
    }

    /// 割り込み状態・見張り・キープアライブの一括初期化（v0.50）。
    /// 曲開始・停止・エラー・出力先変更・手動再生で状態を残留させない
    private func resetInterruptionState() {
        stopInterruptionWatch()
        isInterrupted = false
        wasPlayingBeforeInterruption = false
        interruptionResumeDone = false
        remotePauseAt = nil
        remotePauseWasPlaying = false
    }

    /// 前面復帰時の1回確認：割り込み中で他アプリの音が止んでいれば再開
    private func checkInterruptionWatchOnce() {
        guard isInterrupted, wasPlayingBeforeInterruption,
              !interruptionResumeDone, otherAudioIsQuiet else { return }
        resumeAfterInterruption(source: "見張り（前面復帰）")
    }

    /// 無音キープアライブ開始。メモリ上で生成した無音WAVを
    /// mixWithOthersでループ再生し、他アプリと競合せずに凍結を防ぐ
    private func startKeepAliveIfNeeded() {
        guard keepAlivePlayer == nil, isInterrupted,
              wasPlayingBeforeInterruption else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default,
                                    options: [.mixWithOthers])
            try session.setActive(true)
            let player = try AVAudioPlayer(data: Self.silentWAVData())
            player.numberOfLoops = -1
            player.volume = 1
            player.prepareToPlay()
            if player.play() {
                keepAlivePlayer = player
                sessionActivatedForPlayback = false
                noteDiagnostic("キープアライブ開始（無音ループ、カテゴリmixWithOthers）")
            } else {
                noteDiagnostic("キープアライブ開始失敗（play不可）")
                try? session.setCategory(.playback, mode: .default)
            }
        } catch {
            noteDiagnostic("キープアライブ開始失敗：\(error.localizedDescription)")
            try? session.setCategory(.playback, mode: .default)
        }
    }

    /// キープアライブ停止＋カテゴリを通常（mixなし）に戻す。
    /// 動いていなければ何もしない（通常再生のカテゴリに触らない）
    private func stopKeepAliveIfNeeded() {
        guard keepAlivePlayer != nil else { return }
        keepAlivePlayer?.stop()
        keepAlivePlayer = nil
        try? AVAudioSession.sharedInstance()
            .setCategory(.playback, mode: .default)
        noteDiagnostic("キープアライブ停止")
    }

    /// 1秒の無音WAV（8kHz/16bit/mono）をメモリ上で生成する
    private static func silentWAVData() -> Data {
        let sampleRate = 8000
        let dataSize = sampleRate * 2
        var data = Data()
        func appendString(_ str: String) { data.append(str.data(using: .ascii)!) }
        func appendUInt32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendUInt16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        appendString("RIFF"); appendUInt32(UInt32(36 + dataSize))
        appendString("WAVEfmt "); appendUInt32(16)
        appendUInt16(1); appendUInt16(1)               // PCM, mono
        appendUInt32(UInt32(sampleRate)); appendUInt32(UInt32(sampleRate * 2))
        appendUInt16(2); appendUInt16(16)              // blockAlign, bits
        appendString("data"); appendUInt32(UInt32(dataSize))
        data.append(Data(count: dataSize))             // 全サンプル0=無音
        return data
    }

    /// 割り込み中の見張り開始。二重起動しない。30分で打ち切る
    private func startInterruptionWatchIfNeeded() {
        startKeepAliveIfNeeded()
        guard interruptionWatchTask == nil,
              isInterrupted, wasPlayingBeforeInterruption else { return }
        noteDiagnostic("見張り開始（他アプリの音が止んだら再開）")
        interruptionWatchTask = Task { @MainActor [weak self] in
            let deadline = Date().addingTimeInterval(30 * 60)
            var quietStreak = 0
            var lastOther: Bool? = nil
            var lastHint: Bool? = nil
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, !Task.isCancelled else { return }
                // 再開済み・自分で止めた等で条件が崩れたら見張り終了
                guard self.isInterrupted, self.wasPlayingBeforeInterruption,
                      !self.interruptionResumeDone else {
                    self.interruptionWatchTask = nil
                    self.stopKeepAliveIfNeeded()
                    return
                }
                if Date() >= deadline {
                    self.noteDiagnostic("見張り終了（30分経過）")
                    self.interruptionWatchTask = nil
                    self.stopKeepAliveIfNeeded()
                    return
                }
                // キープアライブがシステムに止められていたら再開を試みる。
                // 止まったままだと凍結防止が効かず見張り自体が死ぬ（v0.50）
                if let keepAlive = self.keepAlivePlayer, !keepAlive.isPlaying {
                    self.noteDiagnostic("キープアライブ停止を検知→再開試行")
                    self.keepAlivePlayer = nil
                    self.startKeepAliveIfNeeded()
                }
                // 判定値が変わったら診断に残す（実機切り分け用）。
                // hintはログのみで判定には使わない（v0.50）
                let session = AVAudioSession.sharedInstance()
                let other = session.isOtherAudioPlaying
                let hint = session.secondaryAudioShouldBeSilencedHint
                if other != lastOther || hint != lastHint {
                    lastOther = other; lastHint = hint
                    self.noteDiagnostic("見張り判定 otherAudio=\(other) hint=\(hint)")
                }
                // 割り込み直後の一瞬の無音で誤って再開しないよう、
                // isOtherAudioPlaying=falseが連続2回（約3秒）続いたら
                // セッション正常化で主導権を奪って再開する
                if !other {
                    quietStreak += 1
                    if quietStreak >= 2 {
                        if self.activateForPlayback(reason: "見張り奪取") {
                            self.noteDiagnostic("セッション奪取成功")
                            self.interruptionWatchTask = nil
                            self.resumeAfterInterruption(source: "見張り")
                            return
                        } else {
                            self.noteDiagnostic("セッション奪取失敗（見張り継続）")
                            quietStreak = 0
                            self.startKeepAliveIfNeeded()
                        }
                    }
                } else {
                    quietStreak = 0
                }
            }
        }
    }

    private func stopInterruptionWatch() {
        interruptionWatchTask?.cancel()
        interruptionWatchTask = nil
        stopKeepAliveIfNeeded()
    }

    /// 割り込み開始の共通処理。既に割り込み中なら記録済みの
    /// wasPlayingBeforeInterruptionを上書きしない（trueをfalseで潰さない）。
    private func beginInterruption(source: String) {
        var viaRemotePause = false
        if !isInterrupted {
            wasPlayingBeforeInterruption = wantsPlay
            // 直近のリモート一時停止（他アプリ再生時にiOSが送るpauseCommand）
            // の直後なら、その時再生中だったものとして扱う（v0.47）
            if let remotePauseAt,
               Date().timeIntervalSince(remotePauseAt) <= 3,
               remotePauseWasPlaying {
                wasPlayingBeforeInterruption = true
                viaRemotePause = true
            }
            remotePauseAt = nil
            remotePauseWasPlaying = false
        } else if wantsPlay {
            // 二重開始（interruption＋hint等）でも記録を潰さない
            wasPlayingBeforeInterruption = true
        }
        // 開始のたびに再開済みフラグを戻す。前回のtrueが残ると
        // 終了通知が早期returnして割り込み状態が固まる（v0.50）
        interruptionResumeDone = false
        sessionActivatedForPlayback = false
        isInterrupted = true
        noteDiagnostic("\(source)開始\(wasPlayingBeforeInterruption ? "・再生中だった" : "")\(viaRemotePause ? "（リモート一時停止直後）" : "")")
        startInterruptionWatchIfNeeded()
        syncPlaybackState()
        updateNowPlayingInfo()
    }

    /// 割り込み終了後の自動再開の共通処理。interruption .endedと
    /// secondary audio hint .endの両方から呼ばれるが、再開済みなら
    /// 何もしない（冪等）。自分で一時停止していた場合は再開しない。
    private func resumeAfterInterruption(source: String, detail: String = "") {
        if interruptionResumeDone {
            // 終了通知の二重・単独到着でも割り込み状態を残留させない
            stopInterruptionWatch()
            isInterrupted = false
            noteDiagnostic("\(source)終了（再開済みのため無視）\(detail)")
            syncPlaybackState()
            updateNowPlayingInfo()
            return
        }
        stopInterruptionWatch()
        isInterrupted = false
        interruptionResumeDone = true
        if wasPlayingBeforeInterruption {
            wasPlayingBeforeInterruption = false
            // shouldResumeの有無にかかわらず、割り込み前に再生中だったら戻す
            wantsPlay = true
            activateForPlayback(reason: "割り込み再開")
            if let streamPlayer {
                streamPlayer.playImmediately(atRate: 1.0)
            } else if let player {
                player.play()
            }
            // 抽出中（プレイヤー未生成）ならwantsPlayだけ戻し、生成時に開始する
            resetStallTracking(position: currentTime)
            noteDiagnostic("\(source)終了→自動再開\(detail)")
        } else {
            noteDiagnostic("\(source)終了（再生していなかったので再開なし）\(detail)")
        }
        syncPlaybackState()
        updateNowPlayingInfo()
    }

    private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            beginInterruption(source: "割り込み（電話/Siri/他アプリ）")
        case .ended:
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
                .contains(.shouldResume)
            resumeAfterInterruption(source: "割り込み",
                                    detail: "（shouldResume=\(shouldResume)）")
        @unknown default:
            break
        }
    }

    private func handleSecondaryAudioHint(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt,
              let type = AVAudioSession.SilenceSecondaryAudioHintType(rawValue: raw) else { return }
        switch type {
        case .begin:
            beginInterruption(source: "他アプリ再生（secondary audio hint）")
        case .end:
            resumeAfterInterruption(source: "他アプリ再生（secondary audio hint）")
        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
              reason == .oldDeviceUnavailable else { return }
        // イヤホン/Bluetoothが外れたらスピーカーで鳴り続けないよう一時停止。
        // 割り込み状態も一括初期化して残留させない（v0.50）
        let wasWantsPlay = wantsPlay
        wantsPlay = false
        resetInterruptionState()
        streamPlayer?.pause()
        player?.pause()
        if wasWantsPlay {
            noteDiagnostic("出力先が外れた（イヤホン等）→一時停止")
        }
        syncPlaybackState()
        updateNowPlayingInfo()
    }

    private func resetStallTracking(position: Double) {
        stallLastPosition = position
        stallLastAdvanceAt = Date()
    }

    private func failPlayback(_ message: String) {
        streamError = message
        isBuffering = false
        isPlaying = false
        wantsPlay = false
        resetInterruptionState()
        noteDiagnostic("再生エラー：\(message)")
        updateNowPlayingInfo()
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
        // 自分で止めた場合は割り込み終了でも自動再開しない。
        // 割り込み状態・見張り・キープアライブを一括初期化（v0.50）
        resetInterruptionState()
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
            || track.spotifyURI != nil || track.qobuzTrackID != nil
        // qobuzTrackIDのみの旧曲は再生時にYTMで探して紐付ける（互換）
    }

    private func start(_ track: Track) {
        // 旧曲の割り込み状態・見張り・キープアライブを引き継がない（v0.50）
        resetInterruptionState()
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
        lyricsTimingRecorded = false
        current = track
        currentTime = 0
        duration = track.duration
        let effectivelyStreaming = isEffectivelyStreaming(track)
        knownDuration = effectivelyStreaming ? track.duration : 0
        endedHandledFor = nil
        stallRecoveryStage = 0
        stallRecoveryInFlight = false
        displayLastPosition = -1
        lastPositionAdvanceAt = .distantPast
        lastWaitingReasonLogged = nil
        resetStallTracking(position: 0)
        player?.stop()
        player = nil
        stopStream()
        streamError = nil
        streamQualityLabel = ""
        wantsPlay = true
        if !(AppSettings.offlineMode && effectivelyStreaming) {
            activateForPlayback(reason: "曲開始")
        }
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
                playStreamItem(url: url, loudnessLUFS: track.loudnessLUFS)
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
                activateForPlayback(reason: "ローカル再生")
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
        // 検索の補完作業は止めて、タップした曲の抽出に帯域を空ける
        UnifiedSearch.cancelEnrichMissing()
        // 裏処理は独立タスクで短い遅延の後に（歌詞1.2秒/次曲先読み2秒/
        // ジャケット3秒）。今の曲の開始通信とは競合させない
        scheduleDeferredWork(for: track, streaming: effectivelyStreaming)
        if !effectivelyStreaming { onPlay?(track) }
        updateNowPlayingInfo()
    }

    /// 開始直後の裏処理を独立タスクで少しだけ遅らせて始める。
    /// 旧方式（全部まとめて15秒遅延＋直列）は歌詞表示と曲送りを
    /// 遅くしていたため、歌詞1.2秒・次曲先読み2秒・ジャケット3秒に分離。
    /// 曲が切り替わったら全て捨てる。
    private func scheduleDeferredWork(for track: Track, streaming: Bool) {
        lyricsTask?.cancel(); artworkTask?.cancel()
        nextPrefetchTask?.cancel(); autoplayPrefetchTask?.cancel()
        guard !AppSettings.offlineMode else { return }
        let trackID = track.id

        // 歌詞：既に時間付きがあれば取得しない。キャッシュ命中は即表示、
        // 無ければ音が出てすぐ（1.2秒後）取得を始める
        if track.lyrics.isEmpty,
           let cached = LyricsDiskCache.load(
               key: LyricsDiskCache.key(videoID: track.streamVideoID,
                                        title: track.title, artist: track.artist)),
           !cached.isEmpty {
            applyLyrics(cached, to: track)
        } else if track.lyrics.isEmpty {
            lyricsTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard let self, !Task.isCancelled,
                      self.current?.id == trackID else { return }
                await self.fetchAndApplyLyrics(for: track)
            }
        }
        // ジャケット：歌詞表示をブロックしないよう独立。少し後ろ倒し
        if streaming, track.artworkFileName == nil, track.artworkURLString != nil {
            artworkTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, !Task.isCancelled,
                      self.current?.id == trackID else { return }
                await self.fetchAndApplyArtwork(for: track)
            }
        }
        // 次曲先読み（ストリームURL＋歌詞）：歌詞チェーンの後ろに置かない
        if !AppSettings.dataSaver {
            nextPrefetchTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, !Task.isCancelled,
                      self.current?.id == trackID,
                      let i = self.queue.firstIndex(where: { $0.id == trackID }),
                      i + 1 < self.queue.count else { return }
                var next = self.queue[i + 1]
                // 音源未解決の次曲（日本のトップソング等）は先にYTMで紐付けてから
                // 先読みし、曲送り時の検索待ちを無くす
                if next.streamVideoID == nil, next.streamURLString == nil,
                   next.fileName == nil,
                   let songs = try? await YouTubeMusicService.searchSongs(
                    query: "\(next.title) \(next.artist)"),
                   let song = UnifiedSearch.bestMatch(
                    in: songs, title: next.title, artist: next.artist,
                    duration: next.duration,
                    fields: { ($0.title, $0.artist, $0.duration) }) {
                    next.streamVideoID = song.videoID
                    if next.duration <= 0 { next.duration = song.duration }
                    guard !Task.isCancelled, self.current?.id == trackID else { return }
                    self.queue = self.queue.map { $0.id == next.id ? next : $0 }
                    LibraryStore.shared.update(next)
                }
                if self.isEffectivelyStreaming(next), let nextID = next.streamVideoID {
                    YouTubeService.prefetch(videoID: nextID, warm: true,
                                            priority: .userInitiated)
                }
                // 次曲の歌詞も先に取ってキャッシュへ（重いLiriQoは使わない）
                if next.lyrics.isEmpty {
                    _ = await self.fetchLyricsFast(for: next, allowLastResort: false)
                }
            }
        }
        autoplayPrefetchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, !Task.isCancelled,
                  self.current?.id == trackID else { return }
            self.maybePrefetchAutoplay(for: track)
        }
    }

    /// YouTube Music / 試聴URLのストリーミング再生（AVPlayer、バックグラウンド対応）
    /// 最高音質（Opus含む）を試し、AVPlayerが再生できない場合はAACへ自動切替する。
    private func startStream(_ originalTrack: Track) async {
        var track = originalTrack
        // 音源未解決の曲（Spotify取り込み・日本のトップソング・旧バージョンの曲）は
        // 再生時にYTMで探して紐付ける
        if track.streamVideoID == nil,
           track.streamURLString == nil {
            if let songs = try? await YouTubeMusicService.searchSongs(
                query: "\(track.title) \(track.artist)"),
               let song = UnifiedSearch.bestMatch(
                in: songs, title: track.title, artist: track.artist,
                duration: track.duration,
                fields: { ($0.title, $0.artist, $0.duration) }) {
                track.streamVideoID = song.videoID
                if track.duration <= 0 { track.duration = song.duration }
                if current?.id == track.id {
                    current = track
                    if duration <= 0 { duration = track.duration }
                    knownDuration = track.duration
                }
                queue = queue.map { $0.id == track.id ? track : $0 }
                LibraryStore.shared.update(track)
            }
        }
        do {
            let primary: YouTubeService.StreamChoice?
            let directURL: URL?
            if let videoID = track.streamVideoID {
                let choices = try await YouTubeService.playbackChoices(videoID: videoID)
                primary = choices.primary
                directURL = nil
            } else if let string = track.streamURLString, let direct = URL(string: string) {
                primary = nil
                directURL = direct
            } else {
                throw NSError(domain: "MyMusic", code: 4,
                              userInfo: [NSLocalizedDescriptionKey: "再生URLがありません"])
            }
            guard !Task.isCancelled, current?.id == track.id else { return }
            markTiming(primary != nil ? "YTM抽出" : "抽出")
            guard let url = primary?.url ?? directURL else {
                throw NSError(domain: "MyMusic", code: 5,
                              userInfo: [NSLocalizedDescriptionKey: "再生URLがありません"])
            }
            streamQualityLabel = primary?.label ?? ""
            playStreamItem(url: url, userAgent: primary?.userAgent,
                           loudnessLUFS: primary?.loudnessLUFS ?? track.loudnessLUFS)
            if track.streamVideoID != nil { onPlay?(track) }
            syncPlaybackState()
            updateNowPlayingInfo()
        } catch {
            guard current?.id == track.id else { return }
            failPlayback("ストリーミング再生に失敗しました：\(error.localizedDescription)")
        }
    }

    // MARK: - ストール検知・復旧
    /// 再生中なのに位置が約3秒進まない／アイテムがfailedなら復旧する。
    /// 段階: 1)そのまま再開試行 2)新しいURLを取り直して同じ位置から
    /// 3)エラー表示。曲ごとに上限があり無限ループしない。
    /// 開始直後（0:00のまま）も同じ仕組みで拾う。
    private func checkStall(position t: Double) {
        guard wantsPlay, !isInterrupted, let current,
              isEffectivelyStreaming(current),
              streamPlayer?.currentItem != nil else { return }
        if t > stallLastPosition + 0.15 {
            stallLastPosition = t
            stallLastAdvanceAt = Date()
            if stallRecoveryStage > 0, t > stallPosition + 10 {
                stallRecoveryStage = 0   // 十分進んだら復旧カウントを戻す
            }
            return
        }
        if t < stallLastPosition - 1 {
            resetStallTracking(position: t)   // シーク等で位置が戻った
            return
        }
        guard !stallRecoveryInFlight else { return }
        if duration > 0, t >= duration - 2 { return }   // 終わり際は終了処理に任せる
        let itemFailed = streamPlayer?.currentItem?.status == .failed
        let stalledFor = Date().timeIntervalSince(stallLastAdvanceAt)
        guard itemFailed || stalledFor >= 3 else { return }
        recoverFromStall(position: t, itemFailed: itemFailed)
    }

    private func recoverFromStall(position: Double, itemFailed: Bool) {
        guard let track = current else { return }
        stallRecoveryStage += 1
        stallPosition = position
        isBuffering = true
        if stallRecoveryStage == 1 && !itemFailed {
            noteDiagnostic("ストール検知（\(Int(position))秒付近）→再開試行")
            activateForPlayback(reason: "ストール復旧")
            streamPlayer?.playImmediately(atRate: 1.0)
            resetStallTracking(position: position)
            return
        }
        if stallRecoveryStage <= 2 {
            noteDiagnostic("ストール復旧：新しいURLで\(Int(position))秒から再開")
            stallRecoveryInFlight = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.stallRecoveryInFlight = false }
                do {
                    if let videoID = track.streamVideoID {
                        let fresh = try await YouTubeService.freshPlaybackChoices(videoID: videoID)
                        guard self.current?.id == track.id, self.wantsPlay else { return }
                        self.streamQualityLabel = fresh.primary.label
                        self.playStreamItem(
                            url: fresh.primary.url,
                            userAgent: fresh.primary.userAgent,
                            loudnessLUFS: fresh.primary.loudnessLUFS ?? track.loudnessLUFS)
                    } else if let string = track.streamURLString,
                              let url = URL(string: string) {
                        self.playStreamItem(url: url, loudnessLUFS: track.loudnessLUFS)
                    } else {
                        throw NSError(domain: "MyMusic", code: 6,
                                      userInfo: [NSLocalizedDescriptionKey: "再生URLがありません"])
                    }
                    if position > 0.3 {
                        await self.streamPlayer?.seek(
                            to: CMTime(seconds: position, preferredTimescale: 600))
                    }
                    self.resetStallTracking(position: position)
                    self.syncPlaybackState()
                    self.updateNowPlayingInfo()
                } catch {
                    guard self.current?.id == track.id else { return }
                    self.failPlayback("ストリーミング再生に失敗しました：\(error.localizedDescription)")
                }
            }
            return
        }
        failPlayback("再生が止まって復旧できませんでした（通信環境を確認してね）")
    }

    @discardableResult
    private func playStreamItem(url: URL, userAgent: String? = nil, forwardBuffer: Double = 15,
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
        currentStreamItem = item
        currentStreamAsset = asset
        tapAttached = false
        refreshVolumeGain()   // 音量統一/EQがONの時だけタップを装着する
        // 先読みは15秒分確保する（回線の一瞬の落ち込みで止まらないように）。
        // 開始はplayImmediatelyで即鳴らすので、バッファ待ちで開始は遅くならない
        item.preferredForwardBufferDuration = forwardBuffer
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        // AVPlayerを使い回す（毎回新規生成の初期化コストを避ける）
        let avPlayer = streamPlayer ?? AVPlayer()
        avPlayer.volume = crossfadeInVolume
        avPlayer.replaceCurrentItem(with: item)
        // バッファ待ちで再開を遅らせる設定は使わない（v0.42でtrueにしたら
        // 音が鳴っていても「バッファ待ち」評価が長く続き、読み込み中表示が
        // 消えなくなった）。止まった時の復旧は自前のストール復旧が担う
        avPlayer.automaticallyWaitsToMinimizeStalling = false
        stallLastPosition = -1
        stallLastAdvanceAt = Date()
        displayLastPosition = -1
        lastPositionAdvanceAt = .distantPast
        lastWaitingReasonLogged = nil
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
            activateForPlayback(reason: "ストリーム開始")
            avPlayer.playImmediately(atRate: 1.0)
        }
        return item
    }

    /// tickで実位置を受け取り、「実際に進んでいるか」を記録する。
    /// 割り込みフラグが残ったまま位置が進んでいたら（endedが来なかった等）
    /// ここで解除する。シークの跳びは前進として数えない。
    private func notePositionForDisplay(_ t: Double) {
        if displayLastPosition >= 0,
           t > displayLastPosition + 0.1, t < displayLastPosition + 2 {
            lastPositionAdvanceAt = Date()
            if isInterrupted {
                // フラグだけでなく見張り・キープアライブも止める。
                // 放置するとmixカテゴリ＋無音ループが並走する（v0.50）
                resetInterruptionState()
                noteDiagnostic("割り込みフラグ残留を解除（再生が進んでいるため）")
            }
        }
        displayLastPosition = t
    }

    /// バッファ待ちに入った理由を診断に残す（同じ理由の連続記録はしない）
    private func logWaitingReasonIfNeeded() {
        guard let reason = streamPlayer?.reasonForWaitingToPlay else { return }
        let label: String
        if reason == .toMinimizeStalls {
            label = "ストール回避のため待機"
        } else if reason == .evaluatingBufferingRate {
            label = "バッファ速度を評価中"
        } else if reason == .noItemToPlay {
            label = "再生アイテムなし"
        } else {
            label = reason.rawValue
        }
        guard lastWaitingReasonLogged != label else { return }
        lastWaitingReasonLogged = label
        noteDiagnostic("バッファ待ち：\(label)（\(Int(currentTime))秒付近）")
    }

    /// isPlaying / isBuffering をプレイヤーの実状態から同期する（唯一の正）。
    /// 再生中またはバッファ待ち（＝止める操作ができる状態）はpauseアイコン、
    /// 実際に止まっていればplayアイコンになる。
    /// ただしスピナー（isBuffering）は実位置ベース：位置が実際に進んでいる
    /// 間は、内部状態が「バッファ待ち」でも読み込み中表示を出さない。
    private func syncPlaybackState() {
        if isInterrupted && wantsPlay && !positionRecentlyAdvanced {
            // 割り込み中は「再生したい状態」のまま表示し、終了時に自動再開する
            isPlaying = true
            isBuffering = true
            return
        }
        if let streamPlayer {
            switch streamPlayer.timeControlStatus {
            case .playing:
                isPlaying = true; isBuffering = false
                lastWaitingReasonLogged = nil
            case .waitingToPlayAtSpecifiedRate:
                isPlaying = wantsPlay
                isBuffering = wantsPlay && !positionRecentlyAdvanced
                if isBuffering { logWaitingReasonIfNeeded() }
            case .paused:
                isPlaying = false; isBuffering = false
                lastWaitingReasonLogged = nil
            @unknown default:
                isPlaying = streamPlayer.rate > 0
            }
        } else if let player {
            isPlaying = player.isPlaying
            isBuffering = false
        }
    }

    /// ジャケット取得（歌詞とは独立。失敗しても再生・歌詞に影響しない）
    private func fetchAndApplyArtwork(for track: Track) async {
        guard let string = track.artworkURLString, let url = URL(string: string),
              let data = await MetadataService.downloadArtwork(url),
              let image = UIImage(data: data),
              current?.id == track.id, current?.artworkFileName == nil else { return }
        guard let name = LibraryStore.shared.saveArtwork(data, for: track.id)
        else { return }
        var updated = current ?? track
        updated.artworkFileName = name
        updated.hue = ArtworkColor.extract(image).hue
        current = updated
        queue = queue.map { $0.id == updated.id ? updated : $0 }
        persistToLibrary(updated, artworkOnly: true)
        updateNowPlayingInfo()
    }

    /// 歌詞取得→表示へ反映→永続化（ライブラリ曲はTrackへ、他はディスクキャッシュへ）
    private func fetchAndApplyLyrics(for track: Track) async {
        let result = await fetchLyricsFast(for: track, allowLastResort: true) { [weak self] partial in
            // プレーンが先に取れたら先に表示し、時間付きが来たら差し替える
            Task { @MainActor in self?.applyLyrics(partial, to: track) }
        }
        guard let result, !result.isEmpty else { return }
        applyLyrics(result, to: track)
    }

    private func applyLyrics(_ lyrics: FetchedLyrics, to track: Track) {
        guard current?.id == track.id, !lyrics.isEmpty else { return }
        // 既に時間付きがあるならプレーンで上書きしない
        if let existing = current, !existing.lyrics.isEmpty, lyrics.synced.isEmpty {
            return
        }
        var updated = current ?? track
        updated.lyrics = lyrics.synced
        updated.plainLyrics = lyrics.plain
        current = updated
        if !lyricsTimingRecorded {
            lyricsTimingRecorded = true
            markTiming("歌詞表示")
        }
        queue = queue.map { $0.id == updated.id ? updated : $0 }
        persistToLibrary(updated, artworkOnly: false)
    }

    /// ライブラリに同じ曲（id一致、無ければstreamVideoID一致）があれば
    /// 歌詞/ジャケットを保存して、次回は取得なしで表示できるようにする
    private func persistToLibrary(_ track: Track, artworkOnly: Bool) {
        let store = LibraryStore.shared
        let match = store.tracks.first(where: { $0.id == track.id })
            ?? track.streamVideoID.flatMap { vid in
                store.tracks.first(where: { $0.streamVideoID == vid })
            }
        guard var saved = match else { return }
        var changed = false
        if artworkOnly {
            if saved.artworkFileName == nil, let name = track.artworkFileName {
                saved.artworkFileName = name
                saved.hue = track.hue
                changed = true
            }
        } else if saved.lyrics.isEmpty, !track.lyrics.isEmpty {
            saved.lyrics = track.lyrics
            saved.plainLyrics = track.plainLyrics
            changed = true
        } else if saved.lyrics.isEmpty, saved.plainLyrics.isEmpty,
                  !track.plainLyrics.isEmpty {
            saved.plainLyrics = track.plainLyrics
            changed = true
        }
        if changed { store.update(saved) }
    }

    /// 歌詞の高速取得：ディスクキャッシュ→YTM公式とLRCLIBの並行レース
    /// （時間付きが取れたら即採用、プレーンは先行表示）→
    /// 最後の砦としてLiriQo（allowLastResort時のみ）。
    /// 結果はディスクキャッシュへ保存する（空記録は1日だけ）。
    private func fetchLyricsFast(for track: Track, allowLastResort: Bool,
                                 onPartial: ((FetchedLyrics) -> Void)? = nil)
        async -> FetchedLyrics? {
        let key = LyricsDiskCache.key(videoID: track.streamVideoID,
                                      title: track.title, artist: track.artist)
        if let cached = LyricsDiskCache.load(key: key) {
            return cached.isEmpty ? nil : cached
        }
        var plainFallback: FetchedLyrics? = nil
        let raced: FetchedLyrics? = await withTaskGroup(
            of: FetchedLyrics?.self
        ) { group in
            if let videoID = track.streamVideoID {
                group.addTask { await YouTubeMusicService.fetchLyrics(videoID: videoID) }
            }
            group.addTask {
                await LyricsService.fetchLRCLIB(
                    title: track.title, artist: track.artist,
                    album: track.album, duration: track.duration)
            }
            var plain: FetchedLyrics? = nil
            for await result in group {
                guard let result, !result.isEmpty else { continue }
                if !result.synced.isEmpty {
                    group.cancelAll()
                    return result
                }
                if plain == nil {
                    plain = result
                    onPartial?(result)
                }
            }
            return plain
        }
        if let raced, !raced.synced.isEmpty {
            LyricsDiskCache.store(raced, key: key)
            return raced
        }
        plainFallback = raced
        if allowLastResort {
            let stripped = LyricsService.stripTitleVariant(track.title)
            let liriTitle = stripped != track.title ? stripped : track.title
            if let liri = await LyricsService.fetchLiriQo(
                title: liriTitle, artist: track.artist, duration: track.duration),
               !liri.isEmpty {
                LyricsDiskCache.store(liri, key: key)
                return liri
            }
        }
        if let plainFallback {
            LyricsDiskCache.store(plainFallback, key: key)
            return plainFallback
        }
        // 見つからなかった記録（先読み時は残さない。本取得で再挑戦できるように）
        if allowLastResort {
            LyricsDiskCache.store(FetchedLyrics(), key: key)
        }
        return nil
    }

    private func stopStream() {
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

    /// ユーザー自身の再生/一時停止。リモート一時停止の記録は消し、
    /// 後続の割り込みで誤って自動再開しないようにする
    func toggle() {
        remotePauseAt = nil
        remotePauseWasPlaying = false
        performToggle()
    }

    private func performToggle() {
        wantsPlay.toggle()
        if wantsPlay {
            // 手動再生：見張り再開ではなく、割り込み状態を初期化して
            // セッション正常化（mix解除）してから鳴らす（v0.50）。
            // mixのまま再生するとNow Playing所有者になれず、
            // ホームに戻ると再生中表示が消える
            resetInterruptionState()
            activateForPlayback(reason: "手動再生")
            resetStallTracking(position: currentTime)
        } else {
            // 自分で止めたら再開記録を消し、見張りも止める
            wasPlayingBeforeInterruption = false
            stopInterruptionWatch()
            cancelCrossfade()
        }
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
        // シーク直後の待ちはスピナー表示してよい。進み始めたらtickで消える
        displayLastPosition = clamped
        lastPositionAdvanceAt = .distantPast
        resetStallTracking(position: clamped)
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
                    if wantsPlay {
                        activateForPlayback(reason: "フォールバック再生")
                        fallback.play()
                    }
                    syncPlaybackState()
                    return
                }
            }
            let t = streamPlayer.currentTime().seconds
            if t.isFinite {
                currentTime = t
                notePositionForDisplay(t)
                syncPlaybackState()
                if wantsPlay { accumulateListened(position: t) }
            }
            if !firstSoundRecorded, t.isFinite, t > 0.05, wantsPlay {
                firstSoundRecorded = true
                markTiming("音開始")
            }
            // YouTubeのm4aはAVPlayerが曲長を約2倍に申告することがある
            // （366日が10:48表示等）。既知の曲長がある場合はそちらを正とし、
            // 実終了時刻で次曲へ進める（長い無音の間を作らない）。
            if t.isFinite { checkStall(position: t) }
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
            notePositionForDisplay(player.currentTime)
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
        noteDiagnostic("曲終了→次へ")
        finalizeHistory(completed: true)
        if sleepAtTrackEnd {
            fireSleepTimer()
            return
        }
        if repeatMode == 2, let current { start(current) } else { next() }
    }

    /// リモート一時停止（ロック画面/コントロールセンター操作のほか、
    /// 他アプリ再生時にiOSが送ってくる）。記録してから止めることで、
    /// 直後に割り込みが始まった場合に自動再開の対象にできる（v0.47）
    private func handleRemotePause() {
        if isInterrupted {
            // 割り込み中に来たpauseCommandは他アプリ起因とみなし、
            // 再開記録・見張り・キープアライブを維持する（v0.50）。
            // ここでperformToggleを通すとwasPlayingがfalseに潰れて
            // 見張り全体が死ぬ
            wantsPlay = false
            remotePauseAt = Date()
            remotePauseWasPlaying = wasPlayingBeforeInterruption
            noteDiagnostic("リモート一時停止を受信（割り込み中・再開記録維持）")
            syncPlaybackState()
            updateNowPlayingInfo()
            return
        }
        guard wantsPlay else { return }
        remotePauseAt = Date()
        remotePauseWasPlaying = true
        performToggle()
        noteDiagnostic("リモート一時停止を受信")
    }

    /// プレイヤーが実際に音を出しているか（リモート操作の判定用）
    private var isActuallyPlaying: Bool {
        if let streamPlayer {
            return streamPlayer.timeControlStatus == .playing
        }
        return player?.isPlaying ?? false
    }

    /// リモート再生（ロック画面/イヤホン）。wantsPlay=trueでも
    /// 割り込み中で音が止まっている場合は、正常化して再生し直す（v0.50）
    private func handleRemotePlay() {
        noteDiagnostic("リモート再生を受信")
        if isActuallyPlaying, wantsPlay, !isInterrupted { return }
        if !wantsPlay {
            toggle()
            return
        }
        resetInterruptionState()
        activateForPlayback(reason: "リモート再生")
        resetStallTracking(position: currentTime)
        if let streamPlayer {
            streamPlayer.playImmediately(atRate: 1.0)
        } else if let player {
            player.play()
        }
        syncPlaybackState()
        updateNowPlayingInfo()
    }

    // MARK: - Lock screen / Control Center
    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handleRemotePlay() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.isActuallyPlaying || (self.wantsPlay && !self.isInterrupted) {
                    self.toggle()
                } else {
                    self.handleRemotePlay()
                }
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handleRemotePause() }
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
            // 割り込み中・一時停止中はrate=0で正直に申告する（v0.50）
            MPNowPlayingInfoPropertyPlaybackRate: (isPlaying && !isInterrupted) ? 1.0 : 0.0,
        ]
        // ジャケットは縮小デコード済みキャッシュから（原寸デコードを繰り返さない）
        if let image = LibraryStore.shared.artworkImage(for: current, maxPixel: 512) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState =
            (isPlaying && !isInterrupted) ? .playing : .paused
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
