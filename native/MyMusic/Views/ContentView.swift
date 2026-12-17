import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject var player: PlayerManager
    @EnvironmentObject var library: LibraryStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showNowPlaying = false
    @State private var showQueue = false
    /// 全画面を下スワイプ中の進捗（0...1）。背景の暗転解除に連動する
    @State private var dismissProgress: CGFloat = 0
    @Namespace private var playerNamespace
    @ObservedObject private var pipeline = ImportPipeline.shared
    @State private var showImportConfirm = false
    /// 自前タブバー用（0ホーム 1ライブラリ 2取り込み 3検索）
    @State private var selectedTab = 0
    /// 一度開いたタブは生かし続けて状態（検索文字列・スクロール・遷移）を保持する
    @State private var visitedTabs: Set<Int> = [0]
    @State private var keyboardVisible = false

    var body: some View {
        // GeometryReaderでルートをセーフエリア内に固定する。
        // これが無いと、再生画面のignoresSafeAreaな背景に引っ張られて
        // ZStack全体が画面いっぱいに広がり、下のコンテンツまで
        // ステータスバー下へずれることがある。
        GeometryReader { geo in
        ZStack {
            // TabViewは使わない。.toolbar(.hidden, for: .tabBar)をTabViewに付けても
            // システムタブバー（iOS 26のLiquid Glass浮遊バー）は消えず、
            // 自前タブバーと二重に表示された（v0.33実機で確認）。
            // またTabView配下のListは上部セーフエリアを無視して
            // ステータスバー下まで潜り込んだ。
            // 自前タブ切替ならシステムバーは存在せず、コンテンツ領域も
            // VStackで上部セーフエリア〜下部バーの間に確実に区切れる。
            VStack(spacing: 0) {
                ZStack {
                    tabContent(0) { HomeView() }
                    tabContent(1) { LibraryView() }
                    tabContent(2) { ImportView() }
                    tabContent(3) { SearchView() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if !keyboardVisible {
                    bottomBar
                }
            }
            .onReceive(NotificationCenter.default.publisher(
                for: UIResponder.keyboardWillShowNotification)) { _ in
                keyboardVisible = true
            }
            .onReceive(NotificationCenter.default.publisher(
                for: UIResponder.keyboardWillHideNotification)) { _ in
                keyboardVisible = false
            }

            // 全画面プレイヤーはシートではなくオーバーレイ
            // （matchedGeometry遷移と下スワイプ閉じのため）
            if showNowPlaying {
                Color.black
                    .opacity(0.45 * (1 - dismissProgress))
                    .ignoresSafeArea()
                    .transition(.opacity)
                NowPlayingView(namespace: playerNamespace,
                               reduceMotion: reduceMotion,
                               dismissProgress: $dismissProgress,
                               onClose: { setNowPlaying(false) })
                    .environmentObject(player)
                    .environmentObject(library)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // opacity遷移だと再生画面全体が半透明になって
                    // 下のライブラリが透ける「残像」になる（v0.34実機）。
                    // 不透明なカードが下からせり上がる動きにする。
                    .transition(.move(edge: .bottom))
            }

            // キュー追加などの小さな確認表示
            if let message = player.queueMessage {
                VStack {
                    Spacer()
                    Text(message)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 40)
                        .background(Color(red: 0.16, green: 0.16, blue: 0.17),
                                    in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                        .padding(.bottom, showNowPlaying ? 36 : (player.current != nil ? 146 : 74))
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .allowsHitTesting(false)
            }
        }
        .frame(width: geo.size.width, height: geo.size.height)
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85),
                   value: player.queueMessage)
        // 取り込み確認シートの担当はここ（ルート）か再生画面のどちらか一方だけ。
        // 再生画面が開いている間は再生画面側が出すので、ここでは出さない。
        .sheet(isPresented: $showImportConfirm) {
            ImportConfirmView(pipeline: pipeline)
                .environmentObject(library)
        }
        .sheet(isPresented: $showQueue) {
            QueueView()
                .environmentObject(player)
                .environmentObject(library)
        }
        // アーティスト/アルバムページ（曲メニュー・再生画面などから共通で開く）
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
        // ダウンロード完了（候補選択待ち）/ 自動追加完了 / 失敗の触覚
        .onChange(of: pipeline.confirmToken) { _, _ in
            if pipeline.pendingTrack != nil && !pipeline.isBusy { Haptics.success() }
        }
        .onChange(of: pipeline.autoAddedCount) { old, new in
            if new > old { Haptics.success() }
        }
        .onChange(of: pipeline.errorMessage) { _, new in
            if new != nil { Haptics.error() }
        }
        .tint(.white)
        .onOpenURL { url in handleDeepLink(url) }
        .onAppear {
            player.onPlay = { library.recordPlay($0) }
            player.onHistory = { track, listened, completed in
                library.recordHistory(track, listenedSeconds: listened,
                                      completed: completed)
            }
        }
    }

    /// タブの中身。未訪問タブは作らず、訪問済みは透明化して生かし続ける
    /// （状態保持のため。非表示タブはタップもアクセシビリティも無効）
    @ViewBuilder
    private func tabContent<Content: View>(_ value: Int,
                                           @ViewBuilder content: () -> Content) -> some View {
        if visitedTabs.contains(value) {
            content()
                .opacity(selectedTab == value ? 1 : 0)
                .allowsHitTesting(selectedTab == value)
                .accessibilityHidden(selectedTab != value)
                .zIndex(selectedTab == value ? 1 : 0)
        }
    }

    /// ミニプレイヤー＋自前タブバーの一体化バー（ソリッド背景）
    private var bottomBar: some View {
        VStack(spacing: 0) {
            if let track = player.current {
                MiniPlayerView(track: track,
                               namespace: playerNamespace,
                               expanded: showNowPlaying,
                               reduceMotion: reduceMotion,
                               onTap: { setNowPlaying(true) },
                               onQueueTap: { showQueue = true })
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .padding(.bottom, 6)
                .opacity(showNowPlaying ? 0 : 1)
                .animation(.easeOut(duration: 0.15), value: showNowPlaying)
                .allowsHitTesting(!showNowPlaying)
            }
            HStack(spacing: 0) {
                tabButton(0, "ホーム", "house", "house.fill")
                tabButton(1, "ライブラリ", "music.note.list", "music.note.list")
                tabButton(2, "取り込み", "square.and.arrow.down",
                          "square.and.arrow.down.fill")
                tabButton(3, "検索", "magnifyingglass", "magnifyingglass")
            }
            .padding(.top, 6)
            .padding(.bottom, 2)
        }
        .background {
            Theme.bg.ignoresSafeArea(edges: .bottom)
        }
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 0.5)
        }
    }

    private func tabButton(_ value: Int, _ title: String,
                           _ icon: String, _ selectedIcon: String) -> some View {
        let selected = selectedTab == value
        return Button {
            if selected {
                // 再タップ：最上部スクロール等（各画面が受け取る）
                NotificationCenter.default.post(
                    name: .myMusicTabReselect, object: value)
            } else {
                visitedTabs.insert(value)
                selectedTab = value
                NotificationCenter.default.post(
                    name: .myMusicTabSelect, object: value)
            }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: selected ? selectedIcon : icon)
                    .font(.system(size: 20, weight: selected ? .semibold : .regular))
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(selected ? .white : Theme.sub)
            .frame(maxWidth: .infinity, minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    /// ウィジェット / ショートカットからの mymusic:// リンク
    private func handleDeepLink(_ url: URL) {
        guard url.scheme == "mymusic" else { return }
        switch url.host {
        case "play-liked":
            let favorites = library.favorites
            if let first = favorites.randomElement() {
                player.shuffle = true
                player.play(first, in: favorites)
                setNowPlaying(true)
            }
        case "shuffle-library":
            if let first = library.tracks.randomElement() {
                player.shuffle = true
                player.play(first, in: library.tracks)
                setNowPlaying(true)
            }
        case "now-playing":
            if player.current != nil { setNowPlaying(true) }
        case "toggle":
            if player.current != nil { player.toggle() }
        case "next":
            player.next()
        default:
            break
        }
    }

    private func setNowPlaying(_ show: Bool) {
        let animation: Animation = reduceMotion
            ? .easeInOut(duration: 0.25)
            : .spring(response: 0.45, dampingFraction: 0.86)
        withAnimation(animation) {
            showNowPlaying = show
            if !show { dismissProgress = 0 }
        }
    }
}

struct MiniPlayerView: View {
    @EnvironmentObject var player: PlayerManager
    @EnvironmentObject var library: LibraryStore
    let track: Track
    let namespace: Namespace.ID
    let expanded: Bool
    let reduceMotion: Bool
    var onTap: () -> Void = {}
    var onQueueTap: () -> Void = {}
    @State private var dragOffset: CGFloat = 0
    @State private var didSwipe = false
    @State private var crossedThreshold = false
    @State private var playToggleCount = 0

    private var buttonWidth: CGFloat { 52 }

    var body: some View {
        HStack(spacing: 0) {
            // ジャケット＋タイトル領域だけが「開く」＋スワイプ担当。
            // ボタン側にはジェスチャを一切被せない（タップが吸われない）。
            HStack(spacing: 10) {
                JacketView(track: track, size: 38, radius: 7, flexible: true)
                    .frame(width: 38, height: 38)
                    .matchedPlayer(id: "playerJacket", in: namespace,
                                   isSource: !expanded, enabled: !reduceMotion)
                VStack(alignment: .leading, spacing: 1) {
                    Text(track.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(track.artist)
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.sub)
                        .lineLimit(1)
                }
                .opacity(expanded ? 0 : 1)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(Rectangle())
            .offset(x: dragOffset)
            .highPriorityGesture(TapGesture().onEnded {
                if didSwipe { didSwipe = false } else { onTap() }
            })
            .simultaneousGesture(swipeGesture)

            controlButton("backward.fill", size: 18) {
                Haptics.selection()
                player.previous(forceTrack: true)
            }
            // バッファリング中はスピナー表示（タップで一時停止はできる）
            Button {
                playToggleCount += 1
                player.toggle()
            } label: {
                Group {
                    if player.isBuffering {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: buttonWidth, height: 58)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            controlButton("forward.fill", size: 18) {
                Haptics.selection()
                player.next()
            }
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 58)
        .background {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(red: 0.15, green: 0.15, blue: 0.16).opacity(0.98))
        }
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
        .sensoryFeedback(.impact(weight: .light), trigger: playToggleCount)
        .contextMenu {
            Button { onQueueTap() } label: {
                Label("キューを開く", systemImage: "list.bullet")
            }
            Button { player.startRadio(from: track) } label: {
                Label("曲ラジオを開始", systemImage: "dot.radiowaves.left.and.right")
            }
            Button { library.artistRequest = ArtistRequest(name: track.artist) } label: {
                Label("アーティストを見る", systemImage: "person")
            }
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

    // 横スワイプで曲送り：左=次、右=前（タイトル領域のみ）。
    // 指に1:1追従し、90ptを超えた分はラバーバンド。閾値越えで触覚1回。
    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                let dx = value.translation.width
                // 方向ロック：横が十分に優位な時だけ追従する
                guard abs(dx) > abs(value.translation.height) * 1.5 else { return }
                if abs(dx) > 30 { didSwipe = true }
                let over = abs(dx) > 90
                dragOffset = over
                    ? (dx > 0 ? 1 : -1) * (90 + (abs(dx) - 90) * 0.35)
                    : dx
                let crossed = abs(dx) > 55
                if crossed && !crossedThreshold { Haptics.selection() }
                crossedThreshold = crossed
            }
            .onEnded { value in
                let dx = value.translation.width
                let predicted = value.predictedEndTranslation.width
                crossedThreshold = false
                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                    dragOffset = 0
                }
                guard abs(dx) > abs(value.translation.height) * 1.5 else { return }
                if dx < -55 || predicted < -130 {
                    didSwipe = true
                    player.next()
                } else if dx > 55 || predicted > 130 {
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
