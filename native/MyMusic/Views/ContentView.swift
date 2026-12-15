import SwiftUI

struct ContentView: View {
    @EnvironmentObject var player: PlayerManager
    @EnvironmentObject var library: LibraryStore
    @State private var showNowPlaying = false
    @ObservedObject private var pipeline = ImportPipeline.shared
    @State private var showImportConfirm = false

    var body: some View {
        TabView {
            Tab("ホーム", systemImage: "house.fill") { HomeView() }
            Tab("検索", systemImage: "magnifyingglass", role: .search) { SearchView() }
            Tab("ライブラリ", systemImage: "music.note.list") { LibraryView() }
            Tab("取り込み", systemImage: "square.and.arrow.down") { ImportView() }
        }
        .tabBarMinimizeBehavior(.never)
        // tabViewBottomAccessoryはLiquid Glass側がタップを吸って
        // 再生/停止ボタンが誤判定されるため、自前オーバーレイにする
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let track = player.current {
                MiniPlayerView(track: track) { showNowPlaying = true }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 84)  // タブバー(約64+余白)の上に浮かせ、ラベルと被らない
            }
        }
        .sheet(isPresented: $showNowPlaying) {
            NowPlayingView()
                .environmentObject(player)
                .environmentObject(library)
        }
        // 取り込み確認シートの担当はここ（ルート）か再生画面のどちらか一方だけ。
        // 再生画面が開いている間は再生画面側が出すので、ここでは出さない。
        .sheet(isPresented: $showImportConfirm) {
            ImportConfirmView(pipeline: pipeline)
                .environmentObject(library)
        }
        .onChange(of: pipeline.confirmToken) { _, _ in
            if !pipeline.playerSheetOpen && pipeline.pendingTrack != nil {
                showImportConfirm = true
            }
        }
        .onChange(of: pipeline.playerSheetOpen) { _, open in
            // 再生画面を閉じた時点で確認待ちが残っていたらルートで出す
            if !open && pipeline.pendingTrack != nil && !pipeline.isBusy {
                showImportConfirm = true
            }
        }
        .tint(.white)
        .onAppear { player.onPlay = { library.recordPlay($0) } }
    }
}

struct MiniPlayerView: View {
    @EnvironmentObject var player: PlayerManager
    let track: Track
    var onTap: () -> Void = {}
    @State private var dragOffset: CGFloat = 0
    @State private var didSwipe = false

    private var compact: Bool { false }
    private var buttonWidth: CGFloat { 52 }

    var body: some View {
        HStack(spacing: 0) {
            // ジャケット＋タイトル領域だけが「開く」＋スワイプ担当。
            // ボタン側にはジェスチャを一切被せない（タップが吸われない）。
            HStack(spacing: 10) {
                JacketView(track: track, size: 38, radius: 7)
                VStack(alignment: .leading, spacing: 1) {
                    Text(track.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if !compact {
                        Text(track.artist)
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.sub)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(Rectangle())
            .offset(x: dragOffset)
            .highPriorityGesture(TapGesture().onEnded {
                if didSwipe { didSwipe = false } else { onTap() }
            })
            .simultaneousGesture(swipeGesture)

            controlButton("backward.fill", size: 18) { player.previous(forceTrack: true) }
            controlButton(player.isPlaying ? "pause.fill" : "play.fill", size: 20) { player.toggle() }
            controlButton("forward.fill", size: 18) { player.next() }
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 58)
        .background(Color(red: 0.15, green: 0.15, blue: 0.16).opacity(0.98), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.12), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.35), radius: 6, y: 3)
        .overlay(alignment: .bottom) {
            GeometryReader { geo in
                Rectangle()
                    .fill(.white)
                    .frame(width: geo.size.width * progress, height: 1.5)
            }
            .frame(height: 1.5)
            .allowsHitTesting(false)
        }
    }

    private func controlButton(_ icon: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size))
                .foregroundStyle(.white)
                .frame(width: buttonWidth, height: 58)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // 横スワイプで曲送り：左=次、右=前（タイトル領域のみ）
    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 28)
            .onChanged { value in
                let dx = value.translation.width
                guard abs(dx) > abs(value.translation.height) * 1.5 else { return }
                if abs(dx) > 30 { didSwipe = true }
                dragOffset = max(-70, min(70, dx * 0.55))
            }
            .onEnded { value in
                let dx = value.translation.width
                let predicted = value.predictedEndTranslation.width
                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                    dragOffset = 0
                }
                guard abs(dx) > abs(value.translation.height) * 1.5 else { return }
                if dx < -45 || predicted < -110 {
                    didSwipe = true
                    player.next()
                } else if dx > 45 || predicted > 110 {
                    didSwipe = true
                    player.previous(forceTrack: true)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    didSwipe = false
                }
            }
    }

    private var progress: CGFloat {
        guard player.duration > 0 else { return 0 }
        return min(1, CGFloat(player.currentTime / player.duration))
    }
}
