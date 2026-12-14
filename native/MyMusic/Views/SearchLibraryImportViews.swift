import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 検索
struct SearchView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: PlayerManager
    @State private var query = ""
    @AppStorage("recentSearches") private var recentRaw = ""
    @ObservedObject private var network = NetworkMonitor.shared
    @ObservedObject private var pipeline = ImportPipeline.shared
    @State private var unified: [UnifiedSearch.Result] = []
    @State private var previewCandidates: [MetadataCandidate] = []
    @State private var searchingOnline = false
    @State private var onlineError: String? = nil
    @State private var searchedQuery = ""
    @State private var showImportConfirm = false
    @State private var searchCache: [String: [UnifiedSearch.Result]] = [:]

    private var recents: [String] {
        recentRaw.split(separator: "\n").map(String.init)
    }
    private var results: [Track] {
        guard !query.isEmpty else { return [] }
        return library.tracks.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
            $0.artist.localizedCaseInsensitiveContains(query) ||
            $0.album.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    Text("検索")
                        .font(.system(size: 24, weight: .bold)).tracking(-0.3)
                        .foregroundStyle(.white)
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.gray)
                        TextField("曲・アーティスト・歌詞を検索", text: $query)
                            .foregroundStyle(.black)
                            .autocorrectionDisabled()
                            .onSubmit { saveRecent() }
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 44)
                    .background(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                    if query.isEmpty {
                        if !recents.isEmpty {
                            Text("最近の検索").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                            ForEach(recents, id: \.self) { term in
                                Button { query = term } label: {
                                    HStack {
                                        Image(systemName: "clock.arrow.circlepath")
                                            .foregroundStyle(Theme.sub)
                                        Text(term).foregroundStyle(.white)
                                        Spacer()
                                    }
                                    .fullRowHitArea(minHeight: 48)
                                }
                            }
                        }
                        Text("すべて見る").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                        categoryTiles
                    } else if results.isEmpty {
                        Text("ライブラリ内には「\(query)」がありません")
                            .foregroundStyle(Theme.sub)
                            .padding(.top, 24)
                    } else {
                        if let top = results.first {
                            Text("トップ結果").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                            Button { saveRecent(); player.play(top, in: results) } label: {
                                HStack(spacing: 14) {
                                    JacketView(track: top, size: 92, radius: 6)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(top.title).font(.system(size: 20, weight: .bold))
                                            .foregroundStyle(.white).lineLimit(2)
                                        Text("曲 ・ \(top.artist)")
                                            .font(.system(size: 13)).foregroundStyle(Theme.sub)
                                    }
                                    Spacer()
                                }
                                .padding(14).background(Theme.card)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .expandedHitArea(4)
                            }
                            .buttonStyle(PressableStyle())
                        }
                        ForEach(results) { track in
                            Button { saveRecent(); player.play(track, in: results) } label: {
                                TrackRow(track: track, isCurrent: player.current == track)
                            }
                            .buttonStyle(.plain)
                            .contextMenu { TrackMenu(track: track) }
                        }
                    }
                    if !query.isEmpty {
                        onlineSection
                    }
                }
                .padding(.horizontal, 16)
            }
            .background(ScreenBackground())
            .navigationBarHidden(true)
            .task(id: query) { await searchOnline() }
            .sheet(isPresented: $showImportConfirm) {
                ImportConfirmView(pipeline: pipeline)
                    .environmentObject(library)
            }
            .onChange(of: pipeline.pendingTrack?.id) { _, newValue in
                if newValue != nil && !pipeline.isBusy { showImportConfirm = true }
            }
        }
    }

    /// YouTube Music＋Qobuz統合検索（同じ曲は1件、ヒット順）
    @ViewBuilder
    private var onlineSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("曲")
                    .font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                if searchingOnline { ProgressView().tint(.white) }
            }
            if !network.isOnline {
                Text("オフラインのためストリーミング検索は使えません。ライブラリの曲は再生できます")
                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
            } else if let onlineError {
                Text(onlineError).font(.system(size: 13)).foregroundStyle(.red)
            } else if unified.isEmpty && !searchingOnline && searchedQuery == query {
                Text("オンラインでも見つかりませんでした")
                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
            }
            ForEach(unified) { result in
                Button {
                    saveRecent()
                    player.play(result.track, in: unified.map(\.track))
                } label: {
                    HStack(spacing: 12) {
                        if let url = result.track.artworkURLString.map(smallArtworkURL).flatMap(URL.init(string:)) {
                            AsyncImage(url: url) { image in
                                image.resizable().scaledToFill()
                            } placeholder: { Theme.card }
                            .frame(width: 48, height: 48)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(result.track.title).foregroundStyle(.white).lineLimit(1)
                            Text(result.track.album.isEmpty ? result.track.artist
                                 : "\(result.track.artist) ・ \(result.track.album)")
                                .font(.system(size: 13)).foregroundStyle(Theme.sub).lineLimit(1)
                        }
                        Spacer()
                        ForEach(result.badges, id: \.self) { badge in
                            Text(badge)
                                .font(.system(size: 10, weight: .bold))
                                .padding(.horizontal, 6).frame(height: 18)
                                .background(badge == "FLAC" ? Theme.green.opacity(0.2)
                                            : Color.white.opacity(0.1))
                                .foregroundStyle(badge == "FLAC" ? Theme.green : Theme.sub)
                                .clipShape(Capsule())
                        }
                        Text(result.track.durationText)
                            .font(.system(size: 13)).foregroundStyle(Theme.sub)
                    }
                    .fullRowHitArea(minHeight: 56)
                    .opacity(network.isOnline ? 1 : 0.4)
                }
                .buttonStyle(.plain)
                .disabled(!network.isOnline)
                .contextMenu {
                    Button {
                        Task {
                            if let qobuz = result.qobuz {
                                await pipeline.startQobuz(qobuz)
                            } else if let videoID = result.track.streamVideoID {
                                await pipeline.startYouTube(
                                    urlString: "https://www.youtube.com/watch?v=\(videoID)",
                                    known: result.track)
                            }
                        }
                    } label: { Label("ライブラリに追加（取り込み）", systemImage: "arrow.down.circle") }
                }
            }
            if network.isOnline && unified.isEmpty && !previewCandidates.isEmpty {
                Text("iTunes試聴（30秒）")
                    .font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                    .padding(.top, 8)
                ForEach(previewCandidates) { candidate in
                    Button {
                        guard let preview = candidate.previewURL else { return }
                        var track = Track(title: candidate.title, artist: candidate.artist,
                                          album: candidate.album, duration: 30)
                        track.streamURLString = preview.absoluteString
                        track.artworkURLString = candidate.artworkURL?.absoluteString
                        player.play(track, in: [track])
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(candidate.title).foregroundStyle(.white).lineLimit(1)
                                Text(candidate.artist)
                                    .font(.system(size: 13)).foregroundStyle(Theme.sub).lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "play.circle").foregroundStyle(Theme.sub)
                        }
                        .fullRowHitArea(minHeight: 56)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// 検索結果の到着を待たずに段階表示するための受け箱
    private final class SearchBox: @unchecked Sendable {
        private let lock = NSLock()
        var apple: [MetadataCandidate]? = nil
        var songs: [YouTubeMusicService.Song]? = nil
        var qobuz: [QobuzService.QTrack]? = nil
        var songsFailed = false
        func setApple(_ v: [MetadataCandidate]) { lock.lock(); apple = v; lock.unlock() }
        func setSongs(_ v: [YouTubeMusicService.Song]?, failed: Bool) {
            lock.lock(); songs = v; songsFailed = failed; lock.unlock()
        }
        func setQobuz(_ v: [QobuzService.QTrack]) { lock.lock(); qobuz = v; lock.unlock() }
        func snapshot() -> ([MetadataCandidate]?, [YouTubeMusicService.Song]?, [QobuzService.QTrack]?, Bool) {
            lock.lock(); defer { lock.unlock() }
            return (apple, songs, qobuz, songsFailed)
        }
    }

    private func searchOnline() async {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard q.count >= 2 else {
            unified = []; previewCandidates = []; onlineError = nil
            return
        }
        // キャッシュがあれば即表示して終わり（再取得で待たせない）
        if let cached = searchCache[q] {
            unified = cached; searchedQuery = q; searchingOnline = false
            prefetchTop(cached)
            return
        }
        searchingOnline = true
        try? await Task.sleep(nanoseconds: 80_000_000)
        guard !Task.isCancelled, q == query.trimmingCharacters(in: .whitespaces) else { return }
        guard network.isOnline else { searchingOnline = false; return }
        onlineError = nil
        let started = Date()
        // Apple/YTM/Qobuzを並行取得し、返ってきたものから即表示する。
        // 以前は一番遅いソースが返るまで何も出なかった。
        let box = SearchBox()
        let t1 = Task.detached { box.setApple((try? await MetadataService.search(title: q, artist: "")) ?? []) }
        let t2 = Task.detached {
            do { box.setSongs(try await YouTubeMusicService.searchSongs(query: q), failed: false) }
            catch { box.setSongs([], failed: true) }
        }
        let t3 = Task.detached { box.setQobuz(await Self.fetchQobuz(query: q)) }
        defer { t1.cancel(); t2.cancel(); t3.cancel() }
        let artists = Set(library.tracks.map(\.artist))
        var shownApple = false, shownSongs = false, shownQobuz = false
        var enrichStarted = false
        while true {
            if Task.isCancelled || q != query.trimmingCharacters(in: .whitespaces) { return }
            let (apple, songs, qobuz, failed) = box.snapshot()
            let isNew = (apple != nil && !shownApple) || (songs != nil && !shownSongs)
                || (qobuz != nil && !shownQobuz)
            if isNew {
                shownApple = shownApple || apple != nil
                shownSongs = shownSongs || songs != nil
                shownQobuz = shownQobuz || qobuz != nil
                // AppleがまだならYTM/Qobuzだけ先に出し、Apple到着で正しい順に差し替える
                let merged = UnifiedSearch.merge(query: q, ytm: songs ?? [],
                                                 qobuz: qobuz ?? [], itunes: apple ?? [],
                                                 libraryArtists: artists)
                if !merged.isEmpty {
                    unified = merged; searchedQuery = q; onlineError = nil
                    prefetchTop(merged)
                    print("[MyMusic] search \(q) first results \(Int(Date().timeIntervalSince(started) * 1000))ms")
                }
                if let apple { previewCandidates = apple.filter { $0.previewURL != nil } }
                // 補完検索はApple+YTMが揃った時点で裏で開始（表示は待たない）
                if !enrichStarted, let apple, let songs {
                    enrichStarted = true
                    Task { @MainActor in await self.enrichInBackground(query: q, apple: apple, songs: songs,
                                                    box: box, artists: artists) }
                }
            }
            if apple != nil && songs != nil && qobuz != nil {
                if failed && unified.isEmpty {
                    onlineError = "検索に失敗しました（通信環境を確認してね）"
                }
                if !unified.isEmpty { searchCache[q] = unified }
                searchedQuery = q
                searchingOnline = false
                print("[MyMusic] search \(q) done \(Int(Date().timeIntervalSince(started) * 1000))ms")
                return
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    /// Apple上位で音源が無い曲の補完。終わったらバッジだけ静かに更新する
    private func enrichInBackground(query q: String, apple: [MetadataCandidate],
                                    songs: [YouTubeMusicService.Song],
                                    box: SearchBox, artists: Set<String>) async {
        let extra = await UnifiedSearch.enrichMissing(
            itunes: apple, ytm: songs, qobuz: box.snapshot().2 ?? [],
            qobuzActive: QobuzService.shared.isActive)
        guard q == query.trimmingCharacters(in: .whitespaces),
              !extra.ytm.isEmpty || !extra.qobuz.isEmpty else { return }
        let (_, _, qobuzNow, _) = box.snapshot()
        var allSongs = songs
        allSongs += extra.ytm.filter { e in !allSongs.contains { $0.videoID == e.videoID } }
        var allQobuz = qobuzNow ?? []
        allQobuz += extra.qobuz.filter { e in !allQobuz.contains { $0.id == e.id } }
        unified = UnifiedSearch.merge(query: q, ytm: allSongs, qobuz: allQobuz,
                                      itunes: apple, libraryArtists: artists)
        searchCache[q] = unified
        prefetchTop(unified)
    }

    /// 上位曲のストリームURLを先読みして、タップ→再生を即時にする
    private func prefetchTop(_ results: [UnifiedSearch.Result]) {
        for result in results.prefix(5) {
            if let videoID = result.track.streamVideoID {
                YouTubeService.prefetch(videoID: videoID)
            }
        }
        for result in results.prefix(2) {
            if let qid = result.track.qobuzTrackID {
                Task { _ = try? await QobuzService.shared.stream(trackID: qid) }
            }
        }
    }

    private static func fetchQobuz(query: String) async -> [QobuzService.QTrack] {
        guard await QobuzService.shared.isActive else { return [] }
        return (try? await QobuzService.shared.search(query: query, limit: 20)) ?? []
    }

    /// 一覧用に小さいジャケットURLへ（1080px/600pxを48pt表示に使わない）
    private func smallArtworkURL(_ string: String) -> String {
        string
            .replacingOccurrences(of: "=w1080-h1080", with: "=w144-h144")
            .replacingOccurrences(of: "600x600", with: "200x200")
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
                        LinearGradient(colors: [color.opacity(0.85), color.opacity(0.45)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                        Text(name)
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(12)
                    }
                    .frame(height: 92)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .expandedHitArea(4)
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
    @AppStorage("compressOnImport") private var compressOnImport = true
    @AppStorage("keepOriginalFile") private var keepOriginal = false
    @State private var compressing = false
    @State private var compressStatus = ""
    @State private var backupFile: BackupFile? = nil
    @State private var showRestorePicker = false
    @State private var backupStatus = ""
    @AppStorage("lastLibraryBackupAt") private var lastBackupAt: Double = 0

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
                LazyVStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("ライブラリ")
                            .font(.system(size: 24, weight: .bold)).tracking(-0.3)
                            .foregroundStyle(.white)
                        Spacer()
                        NavigationLink { SettingsView() } label: {
                            Image(systemName: "gearshape")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        Button { showNewPlaylist = true } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44).expandedHitArea(8)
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
                            EmptyStateView(title: library.tracks.isEmpty ? "まだ曲がありません" : "ここには曲がありません")
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
            .background(ScreenBackground())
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
                    ChipView(name: name, selected: chip == name) { chip = name }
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
                .expandedHitArea(horizontal: 8, vertical: 4)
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
                .expandedHitArea(horizontal: 8, vertical: 4)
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
                if let first = tracks.first {
                    JacketView(track: first, size: 220, radius: 8)
                        .shadow(color: .black.opacity(0.5), radius: 20, y: 10)
                        .frame(maxWidth: .infinity)
                }
                Text(title)
                    .font(.system(size: 28, weight: .bold)).tracking(-0.3)
                    .foregroundStyle(.white)
                Text("\(tracks.count)曲 ・ \(totalText)")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.sub)
                HStack(spacing: 20) {
                    Button {
                        player.shuffle = true
                        if let first = tracks.randomElement() { player.play(first, in: tracks) }
                    } label: {
                        Image(systemName: "shuffle")
                            .font(.system(size: 22))
                            .foregroundStyle(player.shuffle ? Theme.green : .white)
                            .frame(width: 44, height: 44).expandedHitArea(8)
                    }
                    .disabled(tracks.isEmpty)
                    Spacer()
                    Button {
                        if let first = tracks.first { player.play(first, in: tracks) }
                    } label: {
                        ZStack {
                            Circle().fill(Theme.green).frame(width: 56, height: 56)
                            Image(systemName: "play.fill")
                                .font(.system(size: 22)).foregroundStyle(.black)
                        }
                        .expandedHitArea(8)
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
        .background(ScreenBackground())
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
    @ObservedObject private var pipeline = ImportPipeline.shared
    @State private var showPicker = false
    @State private var youtubeURL = ""
    // Boolだと「別タブで自動表示を試みて失敗し、trueのまま残る」と
    // ボタンを押しても true→true で何も起きなくなるため、毎回新しいIDで出す
    @State private var confirmPresentation: ConfirmPresentation? = nil

    struct ConfirmPresentation: Identifiable { let id = UUID() }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("取り込み")
                        .font(.system(size: 24, weight: .bold)).tracking(-0.3)
                        .foregroundStyle(.white)

                    Button { showPicker = true } label: {
                        HStack {
                            Image(systemName: "folder")
                            VStack(alignment: .leading, spacing: 2) {
                                Text("ファイルから取り込む").font(.system(size: 16, weight: .semibold))
                                Text("MP3 / M4A / WAV / LRC（タグ・歌詞付きはそのまま追加）")
                                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(Theme.sub)
                        }
                        .foregroundStyle(.white)
                        .padding(16)
                        .background(Theme.card)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        .expandedHitArea(4)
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
                            // バックグラウンドで続くので画面を離れてもOK。
                            // 準備ができたら通知＋候補選択画面が開く
                            Task { await pipeline.startYouTube(urlString: youtubeURL) }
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
                        Text("ダウンロードはバックグラウンドで続くよ。終わったら通知するね。MVの余分な部分は自動で切って、次の画面で調整もできる")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.sub)
                        if let error = pipeline.errorMessage {
                            Text(error).font(.system(size: 13)).foregroundStyle(.red)
                        }
                    }
                    .padding(16)
                    .background(Theme.card)
                    .clipShape(RoundedRectangle(cornerRadius: 14))

                    if pipeline.pendingTrack != nil && !pipeline.isBusy {
                        Button { confirmPresentation = ConfirmPresentation() } label: {
                            HStack {
                                Image(systemName: "checkmark.circle.fill")
                                Text("候補を選ぶ（ダウンロード済み）")
                                    .font(.system(size: 16, weight: .semibold))
                                Spacer()
                                Image(systemName: "chevron.right")
                            }
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                            .background(Theme.green)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                            .contentShape(RoundedRectangle(cornerRadius: 14))
                        }
                        .buttonStyle(.plain)
                    }
                    if !pipeline.compressionReport.isEmpty {
                        Text(pipeline.compressionReport)
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.sub)
                    }
                    if pipeline.autoAddedCount > 0 {
                        Text("\(pipeline.autoAddedCount)曲はタグ・ジャケット・歌詞が揃っていたので、そのままライブラリに追加したよ")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.sub)
                    }
                }
                .padding(.horizontal, 16)
            }
            .background(ScreenBackground())
            .navigationBarHidden(true)
            .fileImporter(isPresented: $showPicker,
                          allowedContentTypes: [.audio, .mp3, .mpeg4Audio, .wav,
                                                UTType(filenameExtension: "lrc") ?? .plainText],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result {
                    let audio = library.copyImportFiles(urls)
                    if !audio.isEmpty {
                        Task {
                            await pipeline.startFiles(audio, library: library)
                            if pipeline.pendingTrack != nil { confirmPresentation = ConfirmPresentation() }
                        }
                    }
                }
            }
            .sheet(item: $confirmPresentation) { _ in
                ImportConfirmView(pipeline: pipeline)
                    .environmentObject(library)
            }
            .onChange(of: pipeline.pendingTrack?.id) { _, newValue in
                if newValue != nil && !pipeline.isBusy { confirmPresentation = ConfirmPresentation() }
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
                                Text(track.title).font(.system(size: 17, weight: .bold))
                                    .foregroundStyle(.white)
                                Text(track.artist).foregroundStyle(Theme.sub)
                                Text(pipeline.lyricsStatus.isEmpty
                                     ? (track.lyrics.isEmpty ? "歌詞なし" : "歌詞 \(track.lyrics.count)行")
                                     : pipeline.lyricsStatus)
                                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
                                if pipeline.queueRemaining > 0 {
                                    Text("あと\(pipeline.queueRemaining)曲")
                                        .font(.system(size: 12)).foregroundStyle(Theme.sub)
                                }
                            }
                        }

                        HStack {
                            Text("候補を選ぶ").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                            Spacer()
                            Button("候補を使わない") {
                                Task { await pipeline.skipCandidate() }
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(pipeline.selectedCandidateID == nil ? Theme.green : Theme.sub)
                            .expandedHitArea(horizontal: 12, vertical: 14)
                        }
                        if pipeline.candidates.isEmpty {
                            Text("候補が見つかりませんでした。元の情報のまま登録できます")
                                .font(.system(size: 13)).foregroundStyle(Theme.sub)
                        } else {
                            ForEach(pipeline.candidates) { candidate in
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
                                                .lineLimit(1)
                                            Text([candidate.year.map(String.init),
                                                  candidate.durationText]
                                                .compactMap { $0 }.joined(separator: " ・ "))
                                                .font(.caption).foregroundStyle(Theme.sub)
                                        }
                                        Spacer()
                                        if candidate.trackId == pipeline.selectedCandidateID {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundStyle(Theme.green)
                                        }
                                    }
                                    .frame(minHeight: 56)
                                    .expandedHitArea(horizontal: 8, vertical: 6)
                                }
                            }
                        }

                        HStack {
                            Text("歌詞").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                            if !pipeline.lyricsSource.isEmpty {
                                Text(pipeline.lyricsSource)
                                    .font(.system(size: 12, weight: .semibold))
                                    .padding(.horizontal, 8).frame(height: 22)
                                    .background(Color.white.opacity(0.1))
                                    .foregroundStyle(.white).clipShape(Capsule())
                            }
                            Spacer()
                            Button("歌詞を取り直す") {
                                Task { await pipeline.refetchLyrics() }
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.green)
                            .expandedHitArea(horizontal: 12, vertical: 14)
                        }
                        if pipeline.isBusy {
                            HStack(spacing: 8) {
                                ProgressView().tint(.white)
                                Text(pipeline.lyricsStatus.isEmpty ? pipeline.step.rawValue : pipeline.lyricsStatus)
                                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
                            }
                        } else if track.lyrics.isEmpty && track.plainLyrics.isEmpty {
                            Text("歌詞が見つかりませんでした（LRCLIB → LiriQo → lyrics.ovh 全て確認済み）")
                                .font(.system(size: 13)).foregroundStyle(Theme.sub)
                        } else {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(track.lyrics.prefix(6))) { line in
                                    Text(line.text).font(.system(size: 14)).foregroundStyle(.white)
                                        .lineLimit(1)
                                }
                                if track.lyrics.count > 6 {
                                    Text("…全\(track.lyrics.count)行")
                                        .font(.system(size: 12)).foregroundStyle(Theme.sub)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14).background(Theme.card)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        }

                        Text("トリミング").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                        WaveformTrimView(peaks: pipeline.waveform,
                                         duration: track.duration,
                                         start: $pipeline.trimStart,
                                         end: $pipeline.trimEnd)
                        if !pipeline.importQualityLabel.isEmpty {
                            Text("音質：\(pipeline.importQualityLabel)")
                                .font(.system(size: 13)).foregroundStyle(Theme.sub)
                        }
                        Text(pipeline.autoTrimReason.isEmpty
                             ? "MVの冒頭・末尾の余分な部分を切れるよ"
                             : pipeline.autoTrimReason)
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
            .background(ScreenBackground())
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
                            if await pipeline.nextInQueue() {
                                // 次の曲の候補選択へ
                            } else {
                                dismiss()
                            }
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
                    .expandedHitArea(horizontal: 14, vertical: 14)
                Button("終了を最後に") { end = duration }
                    .expandedHitArea(horizontal: 14, vertical: 14)
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Theme.green)
        }
    }

    private func handle(x: CGFloat, onDrag: @escaping (CGFloat) -> Void) -> some View {
        Rectangle()
            .fill(.white)
            .frame(width: 4, height: 80)
            .frame(width: 44, height: 80)
            .contentShape(Rectangle())
            .offset(x: x - 22)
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

struct BackupFile: Identifiable { let id = UUID(); let url: URL }

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// MARK: - 設定
struct SettingsView: View {
    @EnvironmentObject var library: LibraryStore
    @AppStorage("compressOnImport") private var compressOnImport = true
    @AppStorage("keepOriginalFile") private var keepOriginal = false
    @State private var compressing = false
    @State private var compressStatus = ""
    @State private var backupFile: BackupFile? = nil
    @State private var showRestorePicker = false
    @State private var backupStatus = ""
    @AppStorage("lastLibraryBackupAt") private var lastBackupAt: Double = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                compressionCard
                QobuzSettingsCard()
                backupCard
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(ScreenBackground())
        .navigationTitle("設定")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var totalSizeText: String {
        let total = library.tracks.reduce(Int64(0)) { sum, track in
            guard let name = track.fileName else { return sum }
            return sum + AudioCompressor.fileSize(
                library.documentsURL.appendingPathComponent(name))
        }
        return AudioCompressor.formatSize(total)
    }


    private var compressionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("軽量化（AAC 256kbps）")
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                Spacer()
                Text("合計 \(totalSizeText)")
                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
            }
            Toggle("取り込み時に自動で軽くする", isOn: $compressOnImport)
                .font(.system(size: 14)).foregroundStyle(.white).tint(Theme.green).frame(minHeight: 44)
            Toggle("元ファイルを保持する", isOn: $keepOriginal)
                .font(.system(size: 14)).foregroundStyle(.white).tint(Theme.green).frame(minHeight: 44)
            Button {
                Task { await compressAll() }
            } label: {
                HStack {
                    if compressing { ProgressView().tint(.black) }
                    Text(compressing ? "軽量化中…" : "既存曲を一括軽量化")
                        .font(.system(size: 15, weight: .bold))
                }
                .frame(maxWidth: .infinity).frame(height: 44)
                .background(Theme.green).foregroundStyle(.black)
                .clipShape(Capsule())
            }
            .disabled(compressing || library.tracks.isEmpty)
            if !compressStatus.isEmpty {
                Text(compressStatus).font(.system(size: 13)).foregroundStyle(Theme.sub)
            }
        }
        .padding(16)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }


    private func compressAll() async {
        compressing = true
        var done = 0, skipped = 0
        var beforeTotal: Int64 = 0, afterTotal: Int64 = 0
        for track in library.tracks {
            compressStatus = "軽量化中… \(track.title)"
            do {
                if let result = try await AudioCompressor.compressTrack(track, library: library) {
                    done += 1
                    beforeTotal += result.before
                    afterTotal += result.after
                } else { skipped += 1 }
            } catch { skipped += 1 }
        }
        compressStatus = done > 0
            ? "\(done)曲を軽量化：\(AudioCompressor.formatSize(beforeTotal)) → \(AudioCompressor.formatSize(afterTotal))（\(skipped)曲は変換不要）"
            : "変換が必要な曲はありませんでした"
        compressing = false
    }


    private var backupCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("バックアップ")
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
            Text(lastBackupAt > 0
                 ? "前回：\(Date(timeIntervalSince1970: lastBackupAt).formatted(date: .abbreviated, time: .shortened))。アップデートで消えても、書き出したzipから戻せるよ"
                 : "アップデートで曲が消えても戻せるよう、たまにzipで書き出してファイルに保存してね")
                .font(.system(size: 13)).foregroundStyle(Theme.sub)
            if lastBackupAt == 0 || Date().timeIntervalSince1970 - lastBackupAt > 7 * 24 * 3600 {
                Text("そろそろバックアップしとくと安心だよ")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.green)
            }
            HStack(spacing: 12) {
                Button {
                    do { backupFile = BackupFile(url: try LibraryBackup.export(library: library)) }
                    catch { backupStatus = "書き出しに失敗：\(error.localizedDescription)" }
                } label: {
                    Text("書き出す").font(.system(size: 15, weight: .bold))
                        .frame(maxWidth: .infinity).frame(height: 44)
                        .background(Theme.green).foregroundStyle(.black)
                        .clipShape(Capsule())
                }
                Button { showRestorePicker = true } label: {
                    Text("復元する").font(.system(size: 15, weight: .bold))
                        .frame(maxWidth: .infinity).frame(height: 44)
                        .background(Color.white.opacity(0.12)).foregroundStyle(.white)
                        .clipShape(Capsule())
                }
            }
            if !backupStatus.isEmpty {
                Text(backupStatus).font(.system(size: 13)).foregroundStyle(Theme.sub)
            }
        }
        .padding(16)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .sheet(item: $backupFile) { file in
            ShareSheet(items: [file.url])
        }
        .fileImporter(isPresented: $showRestorePicker,
                      allowedContentTypes: [.zip], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                do {
                    let count = try LibraryBackup.restore(from: url, library: library)
                    backupStatus = "\(count)曲を復元したよ"
                } catch {
                    backupStatus = "復元に失敗：\(error.localizedDescription)"
                }
            }
        }
    }

}
