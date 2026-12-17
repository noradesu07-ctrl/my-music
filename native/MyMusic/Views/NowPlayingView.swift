import SwiftUI
import UIKit
import Translation

struct NowPlayingView: View {
    @EnvironmentObject var player: PlayerManager
    @EnvironmentObject var library: LibraryStore
    let reduceMotion: Bool
    /// 下スワイプ閉じの進捗（縮小・角丸の連動用、画面内完結）
    @State private var dismissProgress: CGFloat = 0
    var onClose: () -> Void = {}
    @State private var showLyricsFull = false
    @State private var showQueue = false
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
    @AppStorage("canvasEnabled") private var canvasEnabled = true

    var body: some View {
        ZStack {
            // 背景はZStackの先頭子として全画面に敷く。
            // .background{}で付けると付ける先と同サイズに拘束され
            // ステータスバー領域に届かない（Apple仕様、v0.36実機）。
            background
            if let track = player.current {
                ScrollView {
                    VStack(spacing: 18) {
                        topBar(track)
                        jacket(track)
                        lyricsPreview(track)
                        titleRow(track)
                        SeekBarView()
                        controls
                        queueSleepRow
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
        // 下スワイプ進捗に連動：移動＋縮小＋角丸。
        // clipShapeは常時付けない。角丸0でもフレームで切り取られ、
        // 背景のignoresSafeAreaが無効になってステータスバー領域に
        // 下の画面がはみ出して見えた（v0.32/v0.33実機）。
        // スワイプ中（進捗>0）だけカード状に切り取る。
        .scaleEffect(1 - dismissProgress * 0.06)
        .offset(y: dismissOffsetY)
        .modifier(DismissClip(progress: dismissProgress))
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
        .onAppear {
            pipeline.playerSheetOpen = true
            dismissOffsetY = 0
            dismissProgress = 0
        }
        .onDisappear { pipeline.playerSheetOpen = false }
        .fullScreenCover(isPresented: $showLyricsFull) {
            if let track = player.current {
                LyricsFullView(track: track, palette: library.palette(for: track))
                    .environmentObject(player)
                    .environmentObject(library)
            }
        }
        .sheet(isPresented: $showQueue) {
            QueueView()
                .environmentObject(player)
                .environmentObject(library)
        }
        // アーティスト/アルバムページはカバー内からも開けるようにする
        // （fullScreenCover提示中はルート側のシートが出せないため）
        .sheet(item: $library.artistRequest) { request in
            NavigationStack { ArtistPageView(name: request.name) }
                .environmentObject(player)
                .environmentObject(library)
                .preferredColorScheme(.dark)
        }
        .sheet(item: $library.albumRequest) { request in
            NavigationStack { AlbumPageView(request: request) }
                .environmentObject(player)
                .environmentObject(library)
                .preferredColorScheme(.dark)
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
                    // offsetを戻さずそのまま閉じる。戻してから遷移すると
                    // 一度上に戻ってから消える二段モーションになる。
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
                .shadow(color: .black.opacity(0.4), radius: 10, y: 6)
                .scaleEffect(1 - min(abs(jacketOffset) / 900, 0.04))
                .offset(x: jacketOffset)
                .contentShape(Rectangle())
                .simultaneousGesture(jacketSwipeGesture)
            // Canvas代替：再生中だけジャケット上に光がゆっくり流れる
            if canvasEnabled, player.isPlaying, !reduceMotion {
                canvasOverlay(track)
                    .offset(x: jacketOffset)
                    .allowsHitTesting(false)
            }
        }
        .frame(height: 318)
    }

    /// Canvas代替のアニメーション（MVの代わりにジャケット色の光を流す）
    private func canvasOverlay(_ track: Track) -> some View {
        let palette = library.palette(for: track)
        return TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            ZStack {
                RadialGradient(
                    colors: [palette.backgroundTop.opacity(0.55), .clear],
                    center: .center, startRadius: 0, endRadius: 190)
                    .offset(x: CGFloat(sin(t * 0.35)) * 90,
                            y: CGFloat(cos(t * 0.27)) * 70)
                RadialGradient(
                    colors: [Color(hue: track.hue, saturation: 0.7, brightness: 0.9)
                        .opacity(0.35), .clear],
                    center: .center, startRadius: 0, endRadius: 150)
                    .offset(x: CGFloat(cos(t * 0.22)) * 100,
                            y: CGFloat(sin(t * 0.31)) * 80)
            }
            .frame(width: 318, height: 318)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .blendMode(.overlay)
        }
        .frame(width: 318, height: 318)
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
        // fullScreenCover提示＋ignoresSafeAreaで画面全体を覆う
        .ignoresSafeArea()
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
            Button {
                if !track.album.isEmpty {
                    library.albumRequest = AlbumRequest(artist: track.artist,
                                                        album: track.album,
                                                        artworkURLString: track.artworkURLString)
                }
            } label: {
                VStack(spacing: 1) {
                    Text("再生中").font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
                    Text(track.album.isEmpty ? track.title : track.album)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                .expandedHitArea(horizontal: 12, vertical: 8)
            }
            .buttonStyle(.plain)
            Spacer()
            Menu {
                Button { showQueue = true } label: { Label("キューを開く", systemImage: "list.bullet") }
                Button { player.startRadio(from: track) } label: {
                    Label("曲ラジオを開始", systemImage: "dot.radiowaves.left.and.right")
                }
                Button { library.artistRequest = ArtistRequest(name: track.artist) } label: {
                    Label("アーティストを見る", systemImage: "person")
                }
                if !track.album.isEmpty {
                    Button {
                        library.albumRequest = AlbumRequest(artist: track.artist,
                                                            album: track.album,
                                                            artworkURLString: track.artworkURLString)
                    } label: { Label("アルバムを見る", systemImage: "square.stack") }
                }
                Menu {
                    ForEach([5, 15, 30, 45, 60], id: \.self) { minutes in
                        Button("\(minutes)分後") { player.setSleepTimer(minutes: minutes) }
                    }
                    Button("曲が終わったら") { player.setSleepAtTrackEnd() }
                    if player.sleepTimerActive {
                        Button("タイマーを消す", role: .destructive) {
                            player.setSleepTimer(minutes: nil)
                        }
                    }
                } label: { Label("スリープタイマー", systemImage: "moon.zzz") }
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
                Button {
                    library.artistRequest = ArtistRequest(name: track.artist)
                } label: {
                    Text(track.artist)
                        .font(.system(size: 15))
                        .foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1)
                        .expandedHitArea(horizontal: 8, vertical: 8)
                }
                .buttonStyle(.plain)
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

    /// コントロール下：スリープ残り表示＋キューボタン
    private var queueSleepRow: some View {
        HStack {
            if player.sleepAtTrackEnd {
                Label("曲が終わったら止まるよ", systemImage: "moon.zzz.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.green)
            } else if let remaining = player.sleepRemainingSeconds {
                Label("あと\(sleepText(remaining))で止まるよ",
                      systemImage: "moon.zzz.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.green)
            }
            Spacer()
            Button { showQueue = true } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .expandedHitArea(8)
            }
            .buttonStyle(PressableStyle())
        }
        .frame(height: 32)
    }

    private func sleepText(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s >= 3600 { return "\(s / 3600)時間\((s % 3600) / 60)分" }
        if s >= 60 { return "\(s / 60)分\(s % 60)秒" }
        return "\(s)秒"
    }

    /// ジャケット下の歌詞プレビュー（現在行＋次の行、タップで全画面）
    @ViewBuilder
    private func lyricsPreview(_ track: Track) -> some View {
        let lines = track.adjustedLyrics
        if !lines.isEmpty {
            let active = activeIndex(in: track) ?? 0
            Button { showLyricsFull = true } label: {
                VStack(spacing: 3) {
                    Text(lines[active].text.isEmpty ? "♪" : lines[active].text)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if active + 1 < lines.count {
                        Text(lines[active + 1].text)
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.5))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity)
                .expandedHitArea(horizontal: 8, vertical: 6)
                .animation(.easeOut(duration: 0.25), value: active)
            }
            .buttonStyle(.plain)
        }
    }

    private var controls: some View {
        HStack {
            Button { Haptics.selection(); player.toggleShuffle() } label: {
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

struct ShareImageItem: Identifiable {
    let id = UUID()
    let image: UIImage
}

/// 歌詞共有カード（画像生成用）
struct LyricsShareCard: View {
    let lines: [String]
    let title: String
    let artist: String
    let palette: ArtworkPalette
    let artwork: UIImage?

    var body: some View {
        ZStack {
            LinearGradient(colors: [palette.fullscreenTop, .black],
                           startPoint: .top, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 18) {
                if let artwork {
                    Image(uiImage: artwork)
                        .resizable().scaledToFill()
                        .frame(width: 72, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 24, weight: .bold)).tracking(-0.3)
                            .foregroundStyle(.white)
                    }
                }
                Spacer()
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white).lineLimit(1)
                    Text(artist)
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.65)).lineLimit(1)
                    Text("MyMusic")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.4))
                        .padding(.top, 6)
                }
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(width: 360, height: 450)
    }
}

struct LyricsFullView: View {
    @EnvironmentObject var player: PlayerManager
    @EnvironmentObject var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    let track: Track
    let palette: ArtworkPalette
    @State private var autoScroll = true
    @State private var playToggleCount = 0
    @State private var selectedLines: Set<Int> = []
    @State private var shareItem: ShareImageItem? = nil
    @AppStorage("lyricsTranslationEnabled") private var translationEnabled = false
    @State private var translatedLines: [Int: String] = [:]
    @State private var translationConfig: TranslationSession.Configuration? = nil
    @State private var translationTargetID = ""
    @State private var translationMessage = ""


    /// 前/次ボタンで曲が変わっても追従する
    private var currentTrack: Track { player.current ?? track }
    private var currentPalette: ArtworkPalette { library.palette(for: currentTrack) }
    private var libraryTrack: Track? {
        library.tracks.first { $0.id == currentTrack.id }
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [currentPalette.fullscreenTop, .black],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(spacing: 0) {
                header
                if !currentTrack.adjustedLyrics.isEmpty {
                    Text(selectedLines.isEmpty
                         ? "行をタップでその位置へ・長押しで選んで共有できるよ"
                         : "\(selectedLines.count)行選択中（共有ボタンでカードを作るよ）")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.5))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 24)
                        .padding(.top, 2)
                }
                if translationEnabled, !translationMessage.isEmpty {
                    Text(translationMessage)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.5))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 24)
                }
                lyricsScroll
                bottomBar
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: playToggleCount)
        .onChange(of: currentTrack.id) { _, _ in
            selectedLines = []
            autoScroll = true
            translatedLines = [:]
            translationMessage = ""
            if translationEnabled { startTranslation() }
        }
        .onAppear {
            if translationEnabled { startTranslation() }
        }
        .translationTask(translationConfig) { session in
            await translateLyrics(session)
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.image])
        }
    }

    private var header: some View {
        HStack(spacing: 4) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44).expandedHitArea(8)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(currentTrack.title)
                    .font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                    .lineLimit(1)
                Text(currentTrack.artist)
                    .font(.system(size: 13)).foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }
            Spacer()
            Button {
                if let libraryTrack {
                    Haptics.light()
                    library.toggleLike(libraryTrack)
                }
            } label: {
                Image(systemName: (libraryTrack?.liked ?? false) ? "heart.fill" : "heart")
                    .font(.system(size: 19))
                    .foregroundStyle(libraryTrack == nil
                                     ? .white.opacity(0.3)
                                     : ((libraryTrack?.liked ?? false) ? Theme.green : .white))
                    .frame(width: 44, height: 44).expandedHitArea(8)
            }
            .disabled(libraryTrack == nil)
            Button {
                Haptics.selection()
                translationEnabled.toggle()
                if translationEnabled {
                    startTranslation()
                } else {
                    translatedLines = [:]
                    translationMessage = ""
                }
            } label: {
                Text("訳")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(translationEnabled ? Theme.green : .white)
                    .frame(width: 44, height: 44).expandedHitArea(8)
            }
            Button { shareCard() } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(currentTrack.adjustedLyrics.isEmpty
                                     ? .white.opacity(0.3) : .white)
                    .frame(width: 44, height: 44).expandedHitArea(8)
            }
            .disabled(currentTrack.adjustedLyrics.isEmpty)
        }
        .padding(.horizontal, 16)
    }

    private var lyricsScroll: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        if currentTrack.adjustedLyrics.isEmpty {
                            Text(currentTrack.plainLyrics.isEmpty
                                 ? "歌詞がありません" : currentTrack.plainLyrics)
                                .font(.system(size: 20, weight: .bold))
                                .foregroundStyle(.white.opacity(0.7))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        ForEach(Array(currentTrack.adjustedLyrics.enumerated()),
                                id: \.element.id) { index, line in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(line.text)
                                    .font(.system(size: 28, weight: .bold)).tracking(-0.3)
                                    .foregroundStyle(selectedLines.contains(index)
                                                     ? Theme.green
                                                     : .white.opacity(opacity(for: index)))
                                if translationEnabled,
                                   let translated = translatedLines[index],
                                   !translated.isEmpty {
                                    Text(translated)
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(Theme.green
                                            .opacity(opacity(for: index)))
                                }
                            }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(selectedLines.contains(index)
                                            ? Color.white.opacity(0.10) : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 8))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .expandedHitArea(horizontal: 12, vertical: 10)
                                .id(index)
                                .onTapGesture {
                                    Haptics.selection()
                                    player.seek(to: line.time)
                                    autoScroll = true
                                }
                                .onLongPressGesture {
                                    Haptics.medium()
                                    if selectedLines.contains(index) {
                                        selectedLines.remove(index)
                                    } else if selectedLines.count < 6 {
                                        selectedLines.insert(index)
                                    }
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

                if !autoScroll {
                    Button {
                        Haptics.selection()
                        autoScroll = true
                        if let activeIndex {
                            withAnimation(.spring(response: 0.5, dampingFraction: 0.88)) {
                                proxy.scrollTo(activeIndex,
                                               anchor: UnitPoint(x: 0.5, y: 0.38))
                            }
                        }
                    } label: {
                        Label("現在行へ", systemImage: "location.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 14)
                            .frame(height: 38)
                            .background(.white, in: Capsule())
                            .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                            .expandedHitArea(horizontal: 4, vertical: 6)
                    }
                    .buttonStyle(PressableStyle())
                    .padding(.trailing, 20)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeOut(duration: 0.2), value: autoScroll)
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 10) {
            Button { Haptics.selection(); player.previous(forceTrack: true) } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 20)).foregroundStyle(.white)
                    .frame(width: 44, height: 48).expandedHitArea(6)
            }
            Text(format(player.currentTime))
                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.65))
            SeekBarView(showTimes: false)
            Button { playToggleCount += 1; player.toggle() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 24)).foregroundStyle(.white)
                    .frame(width: 48, height: 48).expandedHitArea(8)
            }
            Button { Haptics.selection(); player.next() } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 20)).foregroundStyle(.white)
                    .frame(width: 44, height: 48).expandedHitArea(6)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }

    // MARK: - 歌詞翻訳（Apple Translation）
    /// 日本語歌詞なら英語へ、それ以外は日本語へ。言語パックが無い場合は
    /// システムのダウンロード案内が出る。
    private func startTranslation() {
        let text = currentTrack.adjustedLyrics.map(\.text).joined()
            + currentTrack.plainLyrics
        guard !text.isEmpty else {
            translationMessage = "翻訳できる歌詞がありません"
            return
        }
        let hasKana = text.unicodeScalars.contains {
            (0x3040...0x30FF).contains($0.value)
        }
        let targetID = hasKana ? "en" : "ja"
        translationMessage = "翻訳中…"
        if translationConfig != nil, translationTargetID == targetID {
            translationConfig?.invalidate()
        } else {
            translationTargetID = targetID
            translationConfig = TranslationSession.Configuration(
                source: nil,
                target: Locale.Language(identifier: targetID))
        }
    }

    private func translateLyrics(_ session: TranslationSession) async {
        let lines = currentTrack.adjustedLyrics
        guard translationEnabled, !lines.isEmpty else { return }
        let trackID = currentTrack.id
        do {
            let joined = lines.map(\.text).joined(separator: "\n")
            let response = try await session.translate(joined)
            guard currentTrack.id == trackID else { return }
            let parts = response.targetText
                .components(separatedBy: "\n")
            if parts.count == lines.count {
                translatedLines = Dictionary(
                    uniqueKeysWithValues: parts.enumerated().map { ($0.offset, $0.element) })
                translationMessage = ""
            } else {
                // 行数が合わない場合は誤対応を避けて出さない
                translatedLines = [:]
                translationMessage = "翻訳の行数が合わなかったので表示しなかったよ"
            }
        } catch {
            guard currentTrack.id == trackID else { return }
            translationMessage = "翻訳できなかったよ（言語パックのダウンロードが必要かも）"
        }
    }

    /// 選択行（無ければ現在行）で共有カード画像を作る
    private func shareCard() {
        let lines = currentTrack.adjustedLyrics
        guard !lines.isEmpty else { return }
        let indices = selectedLines.isEmpty
            ? [activeIndex ?? 0]
            : selectedLines.sorted()
        let texts = indices.compactMap { i in
            lines.indices.contains(i) ? lines[i].text : nil
        }.filter { !$0.isEmpty }
        guard !texts.isEmpty else { return }
        let card = LyricsShareCard(
            lines: texts, title: currentTrack.title, artist: currentTrack.artist,
            palette: currentPalette,
            artwork: library.artworkImage(for: currentTrack, maxPixel: 256))
        let renderer = ImageRenderer(content: card)
        renderer.scale = 3
        if let image = renderer.uiImage {
            shareItem = ShareImageItem(image: image)
        }
    }

    private var activeIndex: Int? {
        currentTrack.adjustedLyrics.lastIndex { $0.time <= player.currentTime }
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

/// 下スワイプ中だけ角丸で切り取る。進捗0では何も付けない
/// （常時clipShapeだと背景のignoresSafeAreaがフレームで切れて全画面にならない）
private struct DismissClip: ViewModifier {
    let progress: CGFloat
    @ViewBuilder
    func body(content: Content) -> some View {
        if progress > 0 {
            content.clipShape(RoundedRectangle(cornerRadius: progress * 28))
        } else {
            content
        }
    }
}
