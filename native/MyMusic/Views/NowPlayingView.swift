import SwiftUI

struct NowPlayingView: View {
    @EnvironmentObject var player: PlayerManager
    @EnvironmentObject var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var showLyricsFull = false
    @State private var showEdit = false
    @ObservedObject private var pipeline = ImportPipeline.shared
    @State private var showImportConfirm = false
    @State private var showSourceChoice = false

    var body: some View {
        ZStack {
            background
            if let track = player.current {
                ScrollView {
                    VStack(spacing: 18) {
                        topBar(track)
                        JacketView(track: track, size: 318, radius: 14)
                            .shadow(color: .black.opacity(0.4), radius: 10, y: 6)
                        titleRow(track)
                        seekBar
                        controls
                        if track.isStreaming {
                            streamingActions(track)
                        }
                        if track.isStreaming, !player.streamQualityLabel.isEmpty {
                            Text("音質：\(player.streamQualityLabel)")
                                .font(.system(size: 12)).foregroundStyle(Theme.sub)
                        }
                        if let error = player.streamError {
                            Text(error).font(.system(size: 13)).foregroundStyle(.red)
                        }
                        if let error = pipeline.errorMessage {
                            Text(error).font(.system(size: 13)).foregroundStyle(.red)
                                .multilineTextAlignment(.center)
                        }
                        lyricsCard(track)
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 12)
                    .padding(.bottom, 32)
                }
            } else {
                Text("再生中の曲がありません").foregroundStyle(.white)
            }
        }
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
        .animation(.easeInOut(duration: 0.6), value: player.current?.id)
    }

    private func topBar(_ track: Track) -> some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .expandedHitArea(8)
            }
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
                else { library.toggleLike(track) }
            } label: {
                    Label(track.isStreaming ? "ライブラリに追加（取り込み）" : (track.liked ? "お気に入りから外す" : "お気に入りに追加"), systemImage: track.isStreaming ? "arrow.down.circle" : "heart")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .expandedHitArea(8)
            }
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
                else { library.toggleLike(track) }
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
        }
    }

    private var seekBar: some View {
        VStack(spacing: 6) {
            Slider(value: Binding(get: { player.currentTime },
                                  set: { player.seek(to: $0) }),
                   in: 0...max(player.duration, 1))
                .tint(.white)
                .frame(minHeight: 44)
                .expandedHitArea(horizontal: 0, vertical: 8)
            HStack {
                Text(format(player.currentTime))
                Spacer()
                Text("-" + format(max(player.duration - player.currentTime, 0)))
            }
            .font(.system(size: 12))
            .foregroundStyle(.white.opacity(0.65))
        }
    }

    private func format(_ t: Double) -> String {
        let s = Int(t)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private var controls: some View {
        HStack {
            Button { player.shuffle.toggle() } label: {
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
            Button { player.previous() } label: {
                Image(systemName: "backward.fill").font(.system(size: 32)).foregroundStyle(.white)
                    .frame(width: 56, height: 56).expandedHitArea(6)
            }
            Spacer()
            Button { player.toggle() } label: {
                ZStack {
                    Circle().fill(.white).frame(width: 64, height: 64)
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(.black)
                }
                .expandedHitArea(6)
            }
            Spacer()
            Button { player.next() } label: {
                Image(systemName: "forward.fill").font(.system(size: 32)).foregroundStyle(.white)
                    .frame(width: 56, height: 56).expandedHitArea(6)
            }
            Spacer()
            Button { player.repeatMode = (player.repeatMode + 1) % 3 } label: {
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

    private func isActive(_ line: LyricLine, in track: Track) -> Bool {
        activeIndex(in: track) == track.adjustedLyrics.firstIndex(of: line)
    }

    private func activeIndex(in track: Track) -> Int? {
        track.adjustedLyrics.lastIndex { $0.time <= player.currentTime }
    }
}

struct LyricsFullView: View {
    @EnvironmentObject var player: PlayerManager
    @Environment(\.dismiss) private var dismiss
    let track: Track
    let palette: ArtworkPalette
    @State private var autoScroll = true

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
                    Slider(value: Binding(get: { player.currentTime },
                                          set: { player.seek(to: $0) }),
                           in: 0...max(player.duration, 1))
                        .tint(.white)
                        .frame(minHeight: 44)
                        .expandedHitArea(horizontal: 0, vertical: 8)
                    Button { player.toggle() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 24)).foregroundStyle(.white)
                            .frame(width: 48, height: 48).expandedHitArea(8)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
            }
        }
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
