import SwiftUI

struct NowPlayingView: View {
    @EnvironmentObject var player: PlayerManager
    @EnvironmentObject var library: LibraryStore
    let namespace: Namespace.ID
    let reduceMotion: Bool
    /// 下スワイプ閉じの進捗（背景暗転の解除に親が連動させる）
    @Binding var dismissProgress: CGFloat
    var onClose: () -> Void = {}
    @State private var showLyricsFull = false
    @State private var showEdit = false
    @ObservedObject private var pipeline = ImportPipeline.shared
    @State private var showImportConfirm = false
    @State private var showSourceChoice = false
    // ジャケット横スワイプ
    @State private var jacketOffset: CGFloat = 0
    @State private var jacketCrossed = false
    // 下スワイプ閉じ
    @State private var dismissOffsetY: CGFloat = 0
    @State private var dismissLocked = false
    @State private var scrollAtTop = true
    // 触覚トリガー
    @State private var playToggleCount = 0
    @State private var likeCount = 0

    var body: some View {
        ZStack {
            background
            if let track = player.current {
                ScrollView {
                    VStack(spacing: 18) {
                        topBar(track)
                            .transition(.opacity)
                        jacket(track)
                        titleRow(track)
                            .transition(.opacity)
                        SeekBarView()
                            .transition(.opacity)
                        controls
                            .transition(.opacity)
                        if track.isStreaming {
                            streamingActions(track)
                        }
                        if track.isStreaming, !player.streamQualityLabel.isEmpty {
                            Text("音質：\(player.streamQualityLabel)")
                                .font(.system(size: 12)).foregroundStyle(Theme.sub)
                        }
                        if let error = player.streamError {
                            errorRow(error) { player.retryCurrent() }
                        }
                        if let error = pipeline.errorMessage {
                            errorRow(error) {
                                if track.isStreaming { importStreaming(track) }
                            }
                        }
                        lyricsCard(track)
                            .transition(.opacity)
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 12)
                    .padding(.bottom, 32)
                }
                .scrollDisabled(dismissLocked)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.contentInsets.top <= 2
                } action: { _, atTop in
                    scrollAtTop = atTop
                }
            } else {
                Text("再生中の曲がありません").foregroundStyle(.white)
            }
        }
        // 下スワイプ進捗に連動：移動＋縮小＋角丸
        .scaleEffect(1 - dismissProgress * 0.06)
        .offset(y: dismissOffsetY)
        .clipShape(RoundedRectangle(cornerRadius: dismissProgress * 28))
        .shadow(color: .black.opacity(0.4 * dismissProgress), radius: 16, y: 8)
        .simultaneousGesture(dismissGesture)
        .sensoryFeedback(.impact(weight: .light), trigger: playToggleCount)
        .sensoryFeedback(.impact(weight: .light), trigger: likeCount)
        .sheet(isPresented: $showEdit) {
            if let track = player.current {
                TrackEditView(track: track)
                    .environmentObject(library)
                    .environmentObject(player)
            }
        }
        .sheet(isPresented: $showImportConfirm) {
            ImportConfirmView(pipeline: pipeline)
                .environmentObject(library)
        }
        .confirmationDialog("保存する音源を選んで", isPresented: $showSourceChoice,
                            titleVisibility: .visible) {
            if let track = player.current {
                if track.qobuzTrackID != nil {
                    Button(QobuzService.shared.inCooldown
                           ? "Qobuz FLAC（制限中・少し待ってね）"
                           : "Qobuz FLAC（ロスレス）") {
                        Task { await pipeline.startStreaming(track, source: .qobuz) }
                    }
                }
                if track.streamVideoID != nil {
                    Button("YouTube Music") {
                        Task { await pipeline.startStreaming(track, source: .youtubeMusic) }
                    }
                }
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            if let track = player.current {
                Text(sourceAvailabilityText(track))
            }
        }
        .onChange(of: pipeline.confirmToken) { _, _ in
            if pipeline.pendingTrack != nil { showImportConfirm = true }
        }
        .onAppear { pipeline.playerSheetOpen = true }
        .onDisappear { pipeline.playerSheetOpen = false }
        .fullScreenCover(isPresented: $showLyricsFull) {
            if let track = player.current {
                LyricsFullView(track: track, palette: library.palette(for: track))
                    .environmentObject(player)
            }
        }
    }

    // MARK: - 下スワイプで閉じる
    private var dismissGesture: some Gesture {
        DragGesture(minimumDistance: 24)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height
                if !dismissLocked {
                    // 方向ロック：下方向が優位で、スクロールが最上部の時だけ掴む
                    guard scrollAtTop, dy > 24, dy > abs(dx) * 1.6 else { return }
                    dismissLocked = true
                }
                dismissOffsetY = max(0, dy)
                dismissProgress = min(1, max(0, dy / 320))
            }
            .onEnded { value in
                guard dismissLocked else { return }
                dismissLocked = false
                let dy = value.translation.height
                let predicted = value.predictedEndTranslation.height
                if dy > 120 || predicted > 280 {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        dismissOffsetY = 0
                    }
                    onClose()
                } else {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        dismissOffsetY = 0
                        dismissProgress = 0
                    }
                }
            }
    }

    // MARK: - ジャケット（横スワイプ曲送り）
    private func jacket(_ track: Track) -> some View {
        ZStack {
            // スワイプ方向のヒント（ジャケットの裏から覗く）
            HStack {
                Image(systemName: "backward.fill")
                    .opacity(min(1, max(0, jacketOffset / 70)))
                Spacer()
                Image(systemName: "forward.fill")
                    .opacity(min(1, max(0, -jacketOffset / 70)))
            }
            .font(.system(size: 28))
            .foregroundStyle(.white.opacity(0.7))
            .padding(.horizontal, 12)

            JacketView(track: track, size: 318, radius: 14, flexible: true)
                .frame(width: 318, height: 318)
                .matchedPlayer(id: "playerJacket", in: namespace,
                               isSource: true, enabled: !reduceMotion)
                .shadow(color: .black.opacity(0.4), radius: 10, y: 6)
                .scaleEffect(1 - min(abs(jacketOffset) / 900, 0.04))
                .offset(x: jacketOffset)
                .contentShape(Rectangle())
                .simultaneousGesture(jacketSwipeGesture)
        }
        .frame(height: 318)
    }

    // 左=次、右=前。指に1:1追従、90pt超はラバーバンド、閾値越えで触覚1回。
    private var jacketSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                let dx = value.translation.width
                guard abs(dx) > abs(value.translation.height) * 1.5 else { return }
                jacketOffset = abs(dx) > 90
                    ? (dx > 0 ? 1 : -1) * (90 + (abs(dx) - 90) * 0.35)
                    : dx
                let crossed = abs(dx) > 70
                if crossed && !jacketCrossed { Haptics.selection() }
                jacketCrossed = crossed
            }
            .onEnded { value in
                let dx = value.translation.width
                let predicted = value.predictedEndTranslation.width
                jacketCrossed = false
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    jacketOffset = 0
                }
                guard abs(dx) > abs(value.translation.height) * 1.5 else { return }
                if dx < -70 || predicted < -160 {
                    player.next()
                } else if dx > 70 || predicted > 160 {
                    player.previous(forceTrack: true)
                }
            }
    }

    /// ジャケット実画像のドミナントカラーから作る背景。曲が変わるとクロスフェード
    private var background: some View {
        ZStack {
            Color.black
            if let track = player.current {
                let palette = library.palette(for: track)
                LinearGradient(colors: [palette.backgroundTop, palette.backgroundMid, .black],
                               startPoint: .top, endPoint: .bottom)
                    .id(track.id)
                    .transition(.opacity)
            }
        }
        .ignoresSafeArea()
        .matchedPlayer(id: "playerBackground", in: namespace,
                       isSource: true, enabled: !reduceMotion)
        .animation(.easeInOut(duration: 0.6), value: player.current?.id)
    }

    /// Liquid Glassの代わりの自前円ボタン背景（半透明円＋境界線）
    private var circleButtonBackground: some View {
        Circle()
            .fill(Color.white.opacity(0.12))
            .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.5))
            .frame(width: 40, height: 40)
    }

    private func topBar(_ track: Track) -> some View {
        HStack {
            Button { onClose() } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(circleButtonBackground)
                    .expandedHitArea(8)
            }
            .buttonStyle(PressableStyle())
            Spacer()
            VStack(spacing: 1) {
                Text("再生中").font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
                Text(track.album.isEmpty ? track.title : track.album)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            Spacer()
            Menu {
                Button { showEdit = true } label: { Label("曲を編集", systemImage: "pencil") }
                Menu {
                    ForEach(library.playlists) { playlist in
                        Button(playlist.name) { library.addToPlaylist(track, playlist: playlist) }
                    }
                } label: { Label("プレイリストに追加", systemImage: "text.badge.plus") }
                Button {
                    if track.isStreaming { importStreaming(track) }
                    else { Haptics.light(); library.toggleLike(track) }
                } label: {
                    Label(track.isStreaming ? "ライブラリに追加（取り込み）" : (track.liked ? "お気に入りから外す" : "お気に入りに追加"), systemImage: track.isStreaming ? "arrow.down.circle" : "heart")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(circleButtonBackground)
                    .expandedHitArea(8)
            }
        }
    }

    private func errorRow(_ message: String, retry: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Text(message)
                .font(.system(size: 13)).foregroundStyle(.red)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            Button("再試行") { retry() }
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 14)
                .frame(height: 36)
                .background(.white, in: Capsule())
                .expandedHitArea(horizontal: 4, vertical: 6)
        }
    }

    /// ストリーミング曲：ライブラリ追加（オフライン用取り込み）＋状態表示
    private func streamingActions(_ track: Track) -> some View {
        VStack(spacing: 10) {
            if player.isBuffering {
                HStack(spacing: 8) {
                    ProgressView().tint(.white)
                    Text("読み込み中…").font(.system(size: 13)).foregroundStyle(.white.opacity(0.7))
                }
            }
            if track.qobuzTrackID != nil || track.streamVideoID != nil {
                Button {
                    importStreaming(track)
                } label: {
                    HStack {
                        if pipeline.isBusy { ProgressView().tint(.black) }
                        Image(systemName: "arrow.down.circle.fill")
                        Text(pipeline.isBusy ? pipeline.step.rawValue : "ライブラリに追加（オフライン再生）")
                            .font(.system(size: 15, weight: .bold))
                    }
                    .frame(maxWidth: .infinity).frame(height: 48)
                    .background(Theme.green).foregroundStyle(.black)
                    .clipShape(Capsule())
                }
                .disabled(pipeline.isBusy)
                Text("ストリーミング再生中（\(track.sourceLabel)）。追加すると候補・歌詞・軽量化をして端末に保存できるよ")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
                    .multilineTextAlignment(.center)
            } else {
                Text(track.sourceLabel).font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
    }

    /// 追加時は必ず音源を選ばせる（両方あれば選択、片方だけなら
    /// 無い方をメッセージで明示してある方だけ選べる）
    private func importStreaming(_ track: Track) {
        showSourceChoice = true
    }

    private func sourceAvailabilityText(_ track: Track) -> String {
        let qobuz = track.qobuzTrackID != nil
            ? (QobuzService.shared.inCooldown ? "Qobuz：制限中" : "Qobuz：あり")
            : "Qobuz：この曲にはありません"
        let ytm = track.streamVideoID != nil
            ? "YouTube Music：あり" : "YouTube Music：この曲にはありません"
        return "\(qobuz) / \(ytm)"
    }

    private func titleRow(_ track: Track) -> some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.system(size: 22, weight: .bold)).tracking(-0.3)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(track.artist)
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }
            Spacer()
            Button {
                if track.isStreaming { importStreaming(track) }
                else { likeCount += 1; library.toggleLike(track) }
            } label: {
                ZStack {
                    Circle()
                        .fill((!track.isStreaming && track.liked) ? Theme.green : Color.clear)
                        .overlay(Circle().stroke((!track.isStreaming && track.liked) ? Theme.green : Color.white.opacity(0.5), lineWidth: 1.5))
                        .frame(width: 32, height: 32)
                    Image(systemName: (!track.isStreaming && track.liked) ? "checkmark" : "plus")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle((!track.isStreaming && track.liked) ? .black : .white.opacity(0.8))
                }
                .expandedHitArea(10)
            }
            .buttonStyle(PressableStyle())
        }
    }

    private var controls: some View {
        HStack {
            Button { Haptics.selection(); player.shuffle.toggle() } label: {
                VStack(spacing: 4) {
                    Image(systemName: "shuffle")
                        .font(.system(size: 20))
                        .foregroundStyle(player.shuffle ? Theme.green : .white)
                    Circle().fill(player.shuffle ? Theme.green : .clear).frame(width: 4, height: 4)
                }
                .frame(width: 44, height: 44)
                .expandedHitArea(8)
            }
            Spacer()
            Button { Haptics.selection(); player.previous() } label: {
                Image(systemName: "backward.fill").font(.system(size: 32)).foregroundStyle(.white)
                    .frame(width: 56, height: 56).expandedHitArea(6)
            }
            Spacer()
            Button { playToggleCount += 1; player.toggle() } label: {
                ZStack {
                    Circle().fill(.white).frame(width: 64, height: 64)
                    if player.isBuffering {
                        ProgressView().tint(.black)
                    } else {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 26))
                            .foregroundStyle(.black)
                    }
                }
                .expandedHitArea(6)
            }
            .buttonStyle(PressableStyle())
            Spacer()
            Button { Haptics.selection(); player.next() } label: {
                Image(systemName: "forward.fill").font(.system(size: 32)).foregroundStyle(.white)
                    .frame(width: 56, height: 56).expandedHitArea(6)
            }
            Spacer()
            Button {
                Haptics.selection()
                player.repeatMode = (player.repeatMode + 1) % 3
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: player.repeatMode == 2 ? "repeat.1" : "repeat")
                        .font(.system(size: 20))
                        .foregroundStyle(player.repeatMode > 0 ? Theme.green : .white)
                    Circle().fill(player.repeatMode > 0 ? Theme.green : .clear).frame(width: 4, height: 4)
                }
                .frame(width: 44, height: 44)
                .expandedHitArea(8)
            }
        }
    }

    private func lyricsCard(_ track: Track) -> some View {
        Button { showLyricsFull = true } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("歌詞").font(.system(size: 15, weight: .bold)).foregroundStyle(.black)
                    Spacer()
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.black.opacity(0.6))
                }
                if track.lyrics.isEmpty {
                    Text("歌詞がありません")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(.black.opacity(0.55))
                } else {
                    // 現在行を中心に窓をずらして自動スクロール風に流す
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(visibleLyrics(track), id: \.offset) { index, line in
                            Text(line.text.isEmpty ? "♪" : line.text)
                                .font(.system(size: index == (activeIndex(in: track) ?? 0) ? 21 : 19,
                                              weight: .bold))
                                .foregroundStyle(index == activeIndex(in: track)
                                                 ? .white : .black.opacity(0.55))
                                .multilineTextAlignment(.leading)
                                .lineLimit(2)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .frame(height: 150, alignment: .topLeading)
                    .clipped()
                    .animation(.easeOut(duration: 0.25),
                               value: activeIndex(in: track))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .background(library.palette(for: track).lyricsCard)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .animation(.easeInOut(duration: 0.35), value: library.palette(for: track))
        }
        .buttonStyle(.plain)
    }

    private func visibleLyrics(_ track: Track) -> [(offset: Int, element: LyricLine)] {
        let lines = track.adjustedLyrics
        guard !lines.isEmpty else { return [] }
        let active = activeIndex(in: track) ?? 0
        let start = max(0, min(active - 1, max(0, lines.count - 4)))
        return Array(lines.enumerated())[start..<min(start + 4, lines.count)]
            .map { (offset: $0.offset, element: $0.element) }
    }

    private func activeIndex(in track: Track) -> Int? {
        track.adjustedLyrics.lastIndex { $0.time <= player.currentTime }
    }
}

/// 自前シークバー：掴むとバーが太く・つまみが拡大し、
/// 指を縦に離すほどスクラブ速度が落ちる（0pt=1倍 / 50=0.5 / 100=0.25 / 150=0.1）。
/// 位置は差分積算で、seekは指を離した時に1回だけ。
struct SeekBarView: View {
    @EnvironmentObject var player: PlayerManager
    var showTimes: Bool = true
    @State private var scrubbing = false
    @State private var scrubTime: Double = 0
    @State private var lastTranslationX: CGFloat = 0
    @State private var speedFactor: Double = 1
    @State private var grabCount = 0
    /// seek直後の表示跳ね戻り防止：実位置が追いつくまで目標値を表示する
    @State private var pendingSeekTime: Double? = nil

    private var displayTime: Double {
        if scrubbing { return scrubTime }
        if let pendingSeekTime { return pendingSeekTime }
        return player.currentTime
    }
    private var fraction: CGFloat {
        guard player.duration > 0 else { return 0 }
        return min(1, max(0, CGFloat(displayTime / player.duration)))
    }

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { geometry in
                let width = geometry.size.width
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.25))
                        .frame(height: scrubbing ? 8 : 4)
                    Capsule()
                        .fill(.white)
                        .frame(width: max(0, width * fraction),
                               height: scrubbing ? 8 : 4)
                    Circle()
                        .fill(.white)
                        .frame(width: 12, height: 12)
                        .scaleEffect(scrubbing ? 1.4 : 1)
                        .offset(x: width * fraction - 6)
                        .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                    if scrubbing && speedFactor < 1 {
                        Text(String(format: "%.2gx", speedFactor))
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .frame(height: 22)
                            .background(Color.white.opacity(0.18), in: Capsule())
                            .offset(x: min(max(0, width * fraction - 24), width - 48),
                                    y: -30)
                    }
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(scrubGesture(width: width))
                .animation(.easeOut(duration: 0.15), value: scrubbing)
            }
            .frame(height: 44)
            if showTimes {
                HStack {
                    Text(format(displayTime))
                    Spacer()
                    Text("-" + format(max(player.duration - displayTime, 0)))
                }
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.65))
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: grabCount)
        .onChange(of: player.currentTime) { _, newValue in
            if let pendingSeekTime, abs(newValue - pendingSeekTime) < 1.5 {
                self.pendingSeekTime = nil
            }
        }
        .onChange(of: player.current?.id) { _, _ in
            pendingSeekTime = nil
            scrubbing = false
        }
    }

    private func scrubGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard player.duration > 0, width > 0 else { return }
                if !scrubbing {
                    scrubbing = true
                    grabCount += 1
                    scrubTime = player.currentTime
                    lastTranslationX = 0
                    speedFactor = 1
                }
                // 縦距離で速度段を決める
                let vertical = abs(value.translation.height)
                speedFactor = vertical < 50 ? 1
                    : vertical < 100 ? 0.5
                    : vertical < 150 ? 0.25 : 0.1
                // 差分積算（速度段が変わっても位置が跳ばない）
                let dx = value.translation.width - lastTranslationX
                lastTranslationX = value.translation.width
                scrubTime = min(max(scrubTime + Double(dx / width) * player.duration * speedFactor, 0),
                                player.duration)
            }
            .onEnded { value in
                guard scrubbing else { return }
                scrubbing = false
                speedFactor = 1
                // ほぼタップならタップ位置へ
                let target: Double
                if abs(value.translation.width) < 4 && abs(value.translation.height) < 4,
                   width > 0, player.duration > 0 {
                    target = min(max(Double(value.location.x / width) * player.duration, 0),
                                 player.duration)
                } else {
                    target = scrubTime
                }
                pendingSeekTime = target
                player.seek(to: target)
                // 実位置が追いつかない場合の保険（表示を固めない）
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    if pendingSeekTime == target { pendingSeekTime = nil }
                }
            }
    }

    private func format(_ t: Double) -> String {
        let s = Int(t)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct LyricsFullView: View {
    @EnvironmentObject var player: PlayerManager
    @Environment(\.dismiss) private var dismiss
    let track: Track
    let palette: ArtworkPalette
    @State private var autoScroll = true
    @State private var playToggleCount = 0

    var body: some View {
        ZStack {
            LinearGradient(colors: [palette.fullscreenTop, .black],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(spacing: 0) {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44).expandedHitArea(8)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(track.title).font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                        Text(track.artist).font(.system(size: 13)).foregroundStyle(.white.opacity(0.65))
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 22) {
                            ForEach(Array(track.adjustedLyrics.enumerated()), id: \.element.id) { index, line in
                                Text(line.text)
                                    .font(.system(size: 28, weight: .bold)).tracking(-0.3)
                                    .foregroundStyle(.white.opacity(opacity(for: index)))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .expandedHitArea(horizontal: 12, vertical: 10)
                                    .id(index)
                                    .onTapGesture {
                                        Haptics.selection()
                                        player.seek(to: line.time)
                                        autoScroll = true
                                    }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 120)
                    }
                    .gesture(DragGesture().onChanged { _ in autoScroll = false })
                    .onChange(of: activeIndex) { _, newValue in
                        guard autoScroll, let newValue else { return }
                        withAnimation(.spring(response: 0.5, dampingFraction: 0.88)) {
                            proxy.scrollTo(newValue, anchor: UnitPoint(x: 0.5, y: 0.38))
                        }
                    }
                }

                HStack(spacing: 16) {
                    Text(format(player.currentTime))
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.65))
                    SeekBarView(showTimes: false)
                    Button { playToggleCount += 1; player.toggle() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 24)).foregroundStyle(.white)
                            .frame(width: 48, height: 48).expandedHitArea(8)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: playToggleCount)
    }

    private var activeIndex: Int? {
        track.adjustedLyrics.lastIndex { $0.time <= player.currentTime }
    }
    private func distance(_ index: Int) -> Int {
        guard let activeIndex else { return 99 }
        return abs(index - activeIndex)
    }
    private func opacity(for index: Int) -> Double {
        switch distance(index) {
        case 0: return 1
        case 1: return 0.55
        case 2: return 0.38
        default: return 0.28
        }
    }
    private func format(_ t: Double) -> String {
        let s = Int(t)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
