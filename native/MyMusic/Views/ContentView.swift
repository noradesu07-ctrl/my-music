import SwiftUI

struct ContentView: View {
    @EnvironmentObject var player: PlayerManager
    @EnvironmentObject var library: LibraryStore
    @State private var showNowPlaying = false

    var body: some View {
        TabView {
            Tab("ホーム", systemImage: "house.fill") { HomeView() }
            Tab("検索", systemImage: "magnifyingglass", role: .search) { SearchView() }
            Tab("ライブラリ", systemImage: "music.note.list") { LibraryView() }
            Tab("取り込み", systemImage: "square.and.arrow.down") { ImportView() }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewBottomAccessory {
            if let track = player.current {
                MiniPlayerView(track: track) { showNowPlaying = true }
            }
        }
        .sheet(isPresented: $showNowPlaying) {
            NowPlayingView()
                .environmentObject(player)
                .environmentObject(library)
        }
        .tint(.white)
        .onAppear { player.onPlay = { library.recordPlay($0) } }
    }
}

struct MiniPlayerView: View {
    @EnvironmentObject var player: PlayerManager
    let track: Track
    var onTap: () -> Void = {}
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @State private var dragOffset: CGFloat = 0
    @State private var didSwipe = false

    var body: some View {
        HStack(spacing: 2) {
            // ジャケット＋タイトル＋余白の全域がタップ可能（ボタン以外）
            Button(action: {
                if didSwipe { didSwipe = false } else { onTap() }
            }) {
                HStack(spacing: 10) {
                    JacketView(track: track, size: 38, radius: 7)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(track.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if placement == .expanded {
                            Text(track.artist)
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.sub)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if placement == .expanded {
                Button { player.previous(forceTrack: true) } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Button { player.toggle() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if placement == .expanded {
                Button { player.next() } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .offset(x: dragOffset)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) {
            GeometryReader { geo in
                Rectangle()
                    .fill(.white)
                    .frame(width: geo.size.width * progress, height: 1.5)
            }
            .frame(height: 1.5)
            .allowsHitTesting(false)
        }
        // 横スワイプで曲送り：左=次、右=前。指に追従させ、タップ誤発火を抑止
        .simultaneousGesture(
            DragGesture(minimumDistance: 15)
                .onChanged { value in
                    let dx = value.translation.width
                    guard abs(dx) > abs(value.translation.height) else { return }
                    if abs(dx) > 30 { didSwipe = true }
                    dragOffset = max(-70, min(70, dx * 0.55))
                }
                .onEnded { value in
                    let dx = value.translation.width
                    let predicted = value.predictedEndTranslation.width
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        dragOffset = 0
                    }
                    guard abs(dx) > abs(value.translation.height) else { return }
                    if dx < -45 || predicted < -110 {
                        didSwipe = true
                        player.next()
                    } else if dx > 45 || predicted > 110 {
                        didSwipe = true
                        player.previous(forceTrack: true)
                    }
                    // ボタンのタップ判定が後から来ても開かないよう少し保持
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        didSwipe = false
                    }
                }
        )
    }

    private var progress: CGFloat {
        guard player.duration > 0 else { return 0 }
        return min(1, CGFloat(player.currentTime / player.duration))
    }
}
