import SwiftUI
import UniformTypeIdentifiers

// MARK: - 検索
struct SearchView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: PlayerManager
    @State private var query = ""
    @AppStorage("recentSearches") private var recentRaw = ""

    private var recents: [String] {
        recentRaw.split(separator: "\n").map(String.init)
    }
    private var results: [Track] {
        guard !query.isEmpty else { return [] }
        return library.tracks.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
            $0.artist.localizedCaseInsensitiveContains(query) ||
            $0.album.localizedCaseInsensitiveContains(query) ||
            $0.plainLyrics.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("検索")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.white)
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.gray)
                        TextField("曲・アーティスト・歌詞を検索", text: $query)
                            .foregroundStyle(.black)
                            .autocorrectionDisabled()
                            .onSubmit { saveRecent() }
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 48)
                    .background(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    if query.isEmpty {
                        if !recents.isEmpty {
                            Text("最近の検索").font(.system(size: 18, weight: .bold)).foregroundStyle(.white)
                            ForEach(recents, id: \.self) { term in
                                Button { query = term } label: {
                                    HStack {
                                        Image(systemName: "clock.arrow.circlepath")
                                            .foregroundStyle(Theme.sub)
                                        Text(term).foregroundStyle(.white)
                                        Spacer()
                                    }
                                    .frame(minHeight: 44)
                                }
                            }
                        }
                        Text("すべて見る").font(.system(size: 18, weight: .bold)).foregroundStyle(.white)
                        categoryTiles
                    } else if results.isEmpty {
                        Text("「\(query)」の結果はありません")
                            .foregroundStyle(Theme.sub)
                            .padding(.top, 24)
                    } else {
                        ForEach(results) { track in
                            Button { saveRecent(); player.play(track, in: results) } label: {
                                TrackRow(track: track, isCurrent: player.current == track)
                            }
                            .buttonStyle(.plain)
                            .contextMenu { TrackMenu(track: track) }
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
            .background(Theme.bg)
            .navigationBarHidden(true)
        }
    }

    private func saveRecent() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        var list = recents.filter { $0 != q }
        list.insert(q, at: 0)
        recentRaw = list.prefix(10).joined(separator: "\n")
    }

    private var categoryTiles: some View {
        let cats: [(String, Color)] = [
            ("J-Pop", Color(red: 0.14, green: 0.56, blue: 0.81)),
            ("バラード", Color(red: 0.47, green: 0.07, blue: 0.70)),
            ("ロック", Color(red: 0.88, green: 0.20, blue: 0.00)),
            ("お気に入り", Color(red: 0.08, green: 0.54, blue: 0.16)),
        ]
        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)],
                         spacing: 12) {
            ForEach(cats, id: \.0) { name, color in
                Button { query = name == "お気に入り" ? "" : name } label: {
                    ZStack(alignment: .topLeading) {
                        color
                        Text(name)
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(12)
                    }
                    .frame(height: 100)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }
}

// MARK: - 曲メニュー
struct TrackMenu: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: PlayerManager
    let track: Track
    var body: some View {
        Button { player.play(track, in: library.tracks) } label: {
            Label("再生", systemImage: "play.fill")
        }
        Button { library.toggleLike(track) } label: {
            Label(track.liked ? "お気に入りから外す" : "お気に入りに追加", systemImage: "heart")
        }
        Menu {
            ForEach(library.playlists) { playlist in
                Button(playlist.name) { library.addToPlaylist(track, playlist: playlist) }
            }
        } label: { Label("プレイリストに追加", systemImage: "text.badge.plus") }
        Button(role: .destructive) { library.delete(track) } label: {
            Label("削除", systemImage: "trash")
        }
    }
}

// MARK: - ライブラリ
struct LibraryView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: PlayerManager
    @State private var chip = "すべて"
    @State private var showNewPlaylist = false
    @State private var newPlaylistName = ""
    @State private var editTrack: Track? = nil

    private var shownTracks: [Track] {
        switch chip {
        case "お気に入り": return library.favorites
        case "最近追加": return library.recentlyAdded
        default: return library.tracks
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("ライブラリ")
                            .font(.system(size: 28, weight: .bold))
                            .foregroundStyle(.white)
                        Spacer()
                        Button { showNewPlaylist = true } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                        }
                    }
                    chips
                    if chip == "プレイリスト" {
                        playlistList
                    } else {
                        ForEach(shownTracks) { track in
                            Button { player.play(track, in: shownTracks) } label: {
                                TrackRow(track: track, isCurrent: player.current == track)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                TrackMenu(track: track)
                                Button { editTrack = track } label: {
                                    Label("曲を編集", systemImage: "pencil")
                                }
                            }
                        }
                        if shownTracks.isEmpty {
                            Text("曲がありません。取り込みタブから追加してね")
                                .foregroundStyle(Theme.sub)
                                .padding(.top, 32)
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
            .background(Theme.bg)
            .navigationBarHidden(true)
            .alert("新しいプレイリスト", isPresented: $showNewPlaylist) {
                TextField("名前", text: $newPlaylistName)
                Button("キャンセル", role: .cancel) { newPlaylistName = "" }
                Button("作成") {
                    if !newPlaylistName.isEmpty { library.createPlaylist(name: newPlaylistName) }
                    newPlaylistName = ""
                }
            }
            .sheet(item: $editTrack) { track in
                TrackEditView(track: track)
                    .environmentObject(library)
                    .environmentObject(player)
            }
        }
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(["すべて", "プレイリスト", "お気に入り", "最近追加"], id: \.self) { name in
                    Button { chip = name } label: {
                        Text(name)
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 12)
                            .frame(height: 32)
                            .background(chip == name ? Theme.green : Color.white.opacity(0.12))
                            .foregroundStyle(chip == name ? .black : .white)
                            .clipShape(Capsule())
                    }
                }
            }
        }
        .padding(.vertical, 8)
    }

    private var playlistList: some View {
        VStack(spacing: 4) {
            // お気に入り（固定）
            NavigationLink {
                PlaylistDetailView(title: "お気に入り", tracks: library.favorites)
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        LinearGradient(colors: [Color.purple, Color.blue],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                        Image(systemName: "heart.fill").foregroundStyle(.white)
                    }
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("お気に入り").foregroundStyle(.white)
                        Text("\(library.favorites.count)曲")
                            .font(.system(size: 13)).foregroundStyle(Theme.sub)
                    }
                    Spacer()
                }
                .frame(minHeight: 64)
            }
            ForEach(library.playlists) { playlist in
                NavigationLink {
                    PlaylistDetailView(title: playlist.name,
                                       tracks: library.tracks(in: playlist),
                                       playlist: playlist)
                } label: {
                    HStack(spacing: 12) {
                        PlaylistCoverView(playlist: playlist)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(playlist.name).foregroundStyle(.white)
                            Text("\(playlist.trackIDs.count)曲")
                                .font(.system(size: 13)).foregroundStyle(Theme.sub)
                        }
                        Spacer()
                    }
                    .frame(minHeight: 64)
                }
                .contextMenu {
                    Button(role: .destructive) { library.deletePlaylist(playlist) } label: {
                        Label("プレイリストを削除", systemImage: "trash")
                    }
                }
            }
        }
    }
}

struct PlaylistDetailView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: PlayerManager
    let title: String
    let tracks: [Track]
    var playlist: Playlist? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(title)
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(.white)
                Text("\(tracks.count)曲 ・ \(totalText)")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.sub)
                HStack {
                    Spacer()
                    Button {
                        if let first = tracks.first { player.play(first, in: tracks) }
                    } label: {
                        ZStack {
                            Circle().fill(Theme.green).frame(width: 56, height: 56)
                            Image(systemName: "play.fill")
                                .font(.system(size: 22)).foregroundStyle(.black)
                        }
                    }
                    .disabled(tracks.isEmpty)
                }
                ForEach(tracks) { track in
                    Button { player.play(track, in: tracks) } label: {
                        TrackRow(track: track, isCurrent: player.current == track)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        TrackMenu(track: track)
                        if let playlist {
                            Button(role: .destructive) {
                                library.removeFromPlaylist(track, playlist: playlist)
                            } label: { Label("プレイリストから外す", systemImage: "minus.circle") }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
        }
        .background(Theme.bg)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var totalText: String {
        let total = Int(tracks.reduce(0) { $0 + $1.duration })
        return "\(total / 60)分"
    }
}

// MARK: - 取り込み
struct ImportView: View {
    @EnvironmentObject var library: LibraryStore
    @StateObject private var pipeline = ImportPipeline()
    @State private var showPicker = false
    @State private var youtubeURL = ""
    @State private var showConfirm = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("取り込み")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.white)

                    Button { showPicker = true } label: {
                        HStack {
                            Image(systemName: "folder")
                            VStack(alignment: .leading, spacing: 2) {
                                Text("ファイルから取り込む").font(.system(size: 16, weight: .semibold))
                                Text("MP3 / M4A / WAV / LRC（候補・歌詞は自動）")
                                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(Theme.sub)
                        }
                        .foregroundStyle(.white)
                        .padding(16)
                        .background(Theme.card)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        Text("YouTubeリンクから取り込む")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                        TextField("https://www.youtube.com/watch?v=...", text: $youtubeURL)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            .padding(.horizontal, 12)
                            .frame(height: 48)
                            .background(Color.white.opacity(0.1))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .foregroundStyle(.white)
                        Button {
                            Task {
                                await pipeline.startYouTube(urlString: youtubeURL)
                                if pipeline.pendingTrack != nil { showConfirm = true }
                            }
                        } label: {
                            HStack {
                                if pipeline.isBusy { ProgressView().tint(.black) }
                                Text(pipeline.isBusy ? pipeline.step.rawValue : "取り込む")
                                    .font(.system(size: 16, weight: .bold))
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(Theme.green)
                            .foregroundStyle(.black)
                            .clipShape(Capsule())
                        }
                        .disabled(pipeline.isBusy || youtubeURL.isEmpty)
                        Text("抽出・候補検索・歌詞取得まで自動。トリミングは次の画面で調整できるよ")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.sub)
                        if let error = pipeline.errorMessage {
                            Text(error).font(.system(size: 13)).foregroundStyle(.red)
                        }
                    }
                    .padding(16)
                    .background(Theme.card)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .padding(.horizontal, 16)
            }
            .background(Theme.bg)
            .navigationBarHidden(true)
            .fileImporter(isPresented: $showPicker,
                          allowedContentTypes: [.audio, .mp3, .mpeg4Audio, .wav,
                                                UTType(filenameExtension: "lrc") ?? .plainText],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result {
                    library.importFiles(urls)
                }
            }
            .sheet(isPresented: $showConfirm) {
                ImportConfirmView(pipeline: pipeline)
                    .environmentObject(library)
            }
        }
    }
}

/// 取り込み確認：候補選択＋波形トリミング
struct ImportConfirmView: View {
    @EnvironmentObject var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var pipeline: ImportPipeline
    @State private var saving = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let track = pipeline.pendingTrack {
                        HStack(spacing: 12) {
                            JacketView(track: track, size: 64, radius: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(track.title).font(.system(size: 18, weight: .bold))
                                    .foregroundStyle(.white)
                                Text(track.artist).foregroundStyle(Theme.sub)
                                Text(track.lyrics.isEmpty ? "歌詞なし" : "歌詞 \(track.lyrics.count)行")
                                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
                            }
                        }

                        if !pipeline.candidates.isEmpty {
                            Text("候補").font(.system(size: 18, weight: .bold)).foregroundStyle(.white)
                            ForEach(pipeline.candidates.prefix(5)) { candidate in
                                Button {
                                    Task { await pipeline.selectCandidate(candidate) }
                                } label: {
                                    HStack {
                                        if let url = candidate.artworkURL {
                                            AsyncImage(url: url) { image in
                                                image.resizable().scaledToFill()
                                            } placeholder: { Theme.card }
                                            .frame(width: 48, height: 48)
                                            .clipShape(RoundedRectangle(cornerRadius: 4))
                                        }
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(candidate.title).foregroundStyle(.white)
                                            Text("\(candidate.artist) ・ \(candidate.album)")
                                                .font(.caption).foregroundStyle(Theme.sub)
                                        }
                                        Spacer()
                                        if candidate.title == track.title,
                                           candidate.artist == track.artist {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundStyle(Theme.green)
                                        }
                                    }
                                }
                            }
                        }

                        Text("トリミング").font(.system(size: 18, weight: .bold)).foregroundStyle(.white)
                        WaveformTrimView(peaks: pipeline.waveform,
                                         duration: track.duration,
                                         start: $pipeline.trimStart,
                                         end: $pipeline.trimEnd)
                        Text("MVの冒頭・末尾の余分な部分を切れるよ（自動提案済み）")
                            .font(.system(size: 13)).foregroundStyle(Theme.sub)
                    } else {
                        Text("取り込みデータがありません").foregroundStyle(Theme.sub)
                    }
                    if let error = pipeline.errorMessage {
                        Text(error).foregroundStyle(.red)
                    }
                }
                .padding(16)
            }
            .background(Theme.bg)
            .navigationTitle("取り込み確認")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { pipeline.reset(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "保存中…" : "ライブラリに追加") {
                        saving = true
                        Task {
                            _ = await pipeline.finalize(library: library)
                            saving = false
                            dismiss()
                        }
                    }
                    .disabled(saving || pipeline.pendingTrack == nil)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

/// 波形＋開始/終了ハンドル
struct WaveformTrimView: View {
    let peaks: [Float]
    let duration: Double
    @Binding var start: Double
    @Binding var end: Double

    var body: some View {
        VStack(spacing: 12) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    HStack(alignment: .center, spacing: 1) {
                        ForEach(Array(peaks.enumerated()), id: \.offset) { index, peak in
                            let t = duration * Double(index) / Double(max(peaks.count, 1))
                            Rectangle()
                                .fill(t >= start && t <= end ? Theme.green : Color.white.opacity(0.25))
                                .frame(width: max(1, geo.size.width / CGFloat(max(peaks.count, 1)) - 1),
                                       height: max(2, CGFloat(peak) * 72))
                        }
                    }
                    // ハンドル
                    handle(x: xPosition(start, width: geo.size.width)) { x in
                        start = min(time(at: x, width: geo.size.width), end - 1)
                    }
                    handle(x: xPosition(end, width: geo.size.width)) { x in
                        end = max(time(at: x, width: geo.size.width), start + 1)
                    }
                }
            }
            .frame(height: 80)
            HStack {
                Text("開始 \(format(start))")
                Spacer()
                Text("長さ \(format(max(end - start, 0)))")
                Spacer()
                Text("終了 \(format(end))")
            }
            .font(.system(size: 13))
            .foregroundStyle(Theme.sub)
            HStack(spacing: 16) {
                Button("開始を0に") { start = 0 }
                Button("終了を最後に") { end = duration }
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Theme.green)
        }
    }

    private func handle(x: CGFloat, onDrag: @escaping (CGFloat) -> Void) -> some View {
        Rectangle()
            .fill(.white)
            .frame(width: 4, height: 80)
            .offset(x: x - 2)
            .gesture(DragGesture().onChanged { value in onDrag(value.location.x) })
    }

    private func xPosition(_ t: Double, width: CGFloat) -> CGFloat {
        guard duration > 0 else { return 0 }
        return width * CGFloat(t / duration)
    }
    private func time(at x: CGFloat, width: CGFloat) -> Double {
        guard width > 0 else { return 0 }
        return min(max(Double(x / width) * duration, 0), duration)
    }
    private func format(_ t: Double) -> String {
        let s = Int(t)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
