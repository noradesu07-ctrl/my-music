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
    @State private var searchCache: [String: [UnifiedSearch.Result]] = [:]
    @State private var showFavorites = false
    @State private var searchRetryToken = 0
    @State private var suggestions: [String] = []
    @State private var chartSongs: [ChartSong] = []
    @FocusState private var searchFocused: Bool

    private var recents: [String] {
        recentRaw.split(separator: "\n").map(String.init)
    }
    private var results: [Track] {
        guard !query.isEmpty else { return [] }
        // 演算子: artist:名前 / album:名前 / title:名前 で絞り込み
        let q = query.trimmingCharacters(in: .whitespaces)
        for (prefix, keyPath) in [("artist:", \Track.artist),
                                  ("album:", \Track.album),
                                  ("title:", \Track.title)] {
            if q.lowercased().hasPrefix(prefix) {
                let term = String(q.dropFirst(prefix.count))
                    .trimmingCharacters(in: .whitespaces)
                guard !term.isEmpty else { return [] }
                return library.tracks.filter {
                    $0[keyPath: keyPath].localizedCaseInsensitiveContains(term)
                }
            }
        }
        return library.tracks.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
            $0.artist.localizedCaseInsensitiveContains(query) ||
            $0.album.localizedCaseInsensitiveContains(query)
        }
    }

    /// ローカル歌詞の全文検索（一致した行を添える）
    private var lyricsResults: [(track: Track, line: LyricLine?)] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard q.count >= 2 else { return [] }
        var out: [(track: Track, line: LyricLine?)] = []
        for track in library.tracks {
            if let line = track.adjustedLyrics.first(where: {
                $0.text.localizedCaseInsensitiveContains(q)
            }) {
                out.append((track: track, line: line))
            } else if track.plainLyrics.localizedCaseInsensitiveContains(q) {
                out.append((track: track, line: nil))
            }
            if out.count >= 10 { break }
        }
        return out
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    Text("検索").id("tabTop")
                        .font(.system(size: 24, weight: .bold)).tracking(-0.3)
                        .foregroundStyle(.white)
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.gray)
                        TextField("曲・アーティスト・歌詞を検索", text: $query)
                            .focused($searchFocused)
                            .foregroundStyle(.black)
                            // ルートの.tint(.white)が効いて白地に白カーソルで
                            // 見えなかった（v0.34実機）。カーソルは緑にする
                            .tint(Theme.green)
                            .autocorrectionDisabled()
                            .onSubmit { saveRecent() }
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 44)
                    .background(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                    if !query.isEmpty && !suggestions.isEmpty {
                        suggestionsSection
                    }
                    if query.isEmpty {
                        if !recents.isEmpty {
                            HStack {
                                Text("最近の検索").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                                Spacer()
                                Button("全て消す") { recentRaw = "" }
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Theme.sub)
                                    .expandedHitArea(horizontal: 10, vertical: 12)
                            }
                            ForEach(recents, id: \.self) { term in
                                HStack(spacing: 4) {
                                    Button { query = term } label: {
                                        HStack {
                                            Image(systemName: "clock.arrow.circlepath")
                                                .foregroundStyle(Theme.sub)
                                            Text(term).foregroundStyle(.white).lineLimit(1)
                                            Spacer()
                                        }
                                        .fullRowHitArea(minHeight: 48)
                                    }
                                    .buttonStyle(.plain)
                                    Button {
                                        recentRaw = recents.filter { $0 != term }
                                            .joined(separator: "\n")
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(Theme.sub)
                                            .frame(width: 40, height: 44)
                                            .expandedHitArea(6)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        if !chartSongs.isEmpty {
                            chartSection
                        }
                        Text("すべて見る").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                        categoryTiles
                        if showFavorites {
                            favoritesSection
                        }
                    } else if results.isEmpty && lyricsResults.isEmpty {
                        Text("ライブラリ内には「\(query)」がありません")
                            .foregroundStyle(Theme.sub)
                            .padding(.top, 24)
                    } else {
                        if !lyricsResults.isEmpty {
                            lyricsSection
                        }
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
            .scrollDismissesKeyboard(.interactively)
            .background(ScreenBackground())
            .navigationBarHidden(true)
            .onReceive(NotificationCenter.default.publisher(
                for: .myMusicTabReselect)) { note in
                if (note.object as? Int) == 3 {
                    withAnimation { proxy.scrollTo("tabTop", anchor: .top) }
                    searchFocused = true
                }
            }
            .onReceive(NotificationCenter.default.publisher(
                for: .myMusicTabSelect)) { note in
                if (note.object as? Int) == 3 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        searchFocused = true
                    }
                }
            }
            .task(id: "\(query)|\(searchRetryToken)") { await searchOnline() }
            .task(id: "suggest|\(query)") { await fetchSuggestions() }
            .task {
                if chartSongs.isEmpty {
                    chartSongs = await MetadataService.topSongsJP()
                }
            }
            }
        }
    }

    /// 統合検索（同じ曲は1件、ヒット順）
    @ViewBuilder
    private var onlineSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("曲")
                    .font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                if searchingOnline { ProgressView().tint(.white) }
            }
            if searchingOnline && unified.isEmpty && network.isOnline {
                // スケルトン（読み込み中の骨組み）
                ForEach(0..<5, id: \.self) { _ in
                    HStack(spacing: 12) {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.white.opacity(0.12))
                            .frame(width: 48, height: 48)
                        VStack(alignment: .leading, spacing: 6) {
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color.white.opacity(0.12))
                                .frame(width: 160, height: 13)
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color.white.opacity(0.08))
                                .frame(width: 100, height: 11)
                        }
                        Spacer()
                    }
                    .frame(minHeight: 56)
                    .redacted(reason: .placeholder)
                }
            }
            if !network.isOnline {
                Text("オフラインのためストリーミング検索は使えません。ライブラリの曲は再生できます")
                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
            } else if let onlineError {
                HStack(spacing: 12) {
                    Text(onlineError).font(.system(size: 13)).foregroundStyle(.red)
                    Button("再試行") {
                        searchCache.removeValue(
                            forKey: query.trimmingCharacters(in: .whitespaces))
                        searchRetryToken += 1
                    }
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    .background(.white, in: Capsule())
                    .expandedHitArea(horizontal: 4, vertical: 6)
                }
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
                                .background(Color.white.opacity(0.1))
                                .foregroundStyle(Theme.sub)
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
                    Button { Haptics.selection(); player.playNext(result.track) } label: {
                        Label("次に再生", systemImage: "text.line.first.and.arrowtriangle.forward")
                    }
                    Button { player.startRadio(from: result.track) } label: {
                        Label("曲ラジオを開始", systemImage: "dot.radiowaves.left.and.right")
                    }
                    Button {
                        library.artistRequest = ArtistRequest(name: result.track.artist)
                    } label: {
                        Label("アーティストを見る", systemImage: "person")
                    }
                    Button { Haptics.selection(); player.addToQueue(result.track) } label: {
                        Label("キューに追加", systemImage: "text.append")
                    }
                    if result.track.streamVideoID != nil {
                        Button {
                            Task { await pipeline.startStreaming(result.track) }
                        } label: {
                            Label("YouTube Musicで保存", systemImage: "arrow.down.circle")
                        }
                    } else if result.track.soundCloudTrackID != nil {
                        Button {
                            Task { await pipeline.startStreaming(result.track) }
                        } label: {
                            Label("SoundCloudで保存", systemImage: "arrow.down.circle")
                        }
                    } else {
                        Button {} label: {
                            Label("YouTube Music・SoundCloud：この曲にはありません",
                                  systemImage: "xmark.circle")
                        }.disabled(true)
                    }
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

    private func searchOnline() async {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard q.count >= 2 else {
            unified = []; previewCandidates = []; onlineError = nil
            return
        }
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
        // Spotify検索を主軸に、Apple(iTunes JP)/YTMは並行取得して
        // 音源とタグ候補を紐付ける。Spotify失敗時はApple主軸へ自動フォールバック
        async let songsTask = YouTubeMusicService.searchSongs(query: q)
        async let appleTask = MetadataService.search(title: q, artist: "")
        async let spotifyTask = SpotifySearchService.search(query: q)
        let apple = (try? await appleTask) ?? []
        let spotify = await spotifyTask
        guard !Task.isCancelled, q == query.trimmingCharacters(in: .whitespaces) else { return }
        let artists = Set(library.tracks.map(\.artist))
        // 主軸が返った時点でまず表示（YTM待ちで空にしない）
        if !spotify.isEmpty || !apple.isEmpty {
            unified = UnifiedSearch.merge(query: q, ytm: [],
                                          itunes: apple, spotify: spotify,
                                          libraryArtists: artists)
            searchedQuery = q
            previewCandidates = apple.filter { $0.previewURL != nil }
        }
        var songs: [YouTubeMusicService.Song] = []
        do {
            songs = try await songsTask
        } catch {
            if unified.isEmpty && apple.isEmpty && spotify.isEmpty {
                onlineError = "検索に失敗しました（通信環境を確認してね）"
            }
        }
        guard !Task.isCancelled, q == query.trimmingCharacters(in: .whitespaces) else { return }
        if !spotify.isEmpty || !apple.isEmpty || !songs.isEmpty {
            unified = UnifiedSearch.merge(query: q, ytm: songs,
                                          itunes: apple, spotify: spotify,
                                          libraryArtists: artists)
            searchedQuery = q
            prefetchTop(unified)
        }
        previewCandidates = apple.filter { $0.previewURL != nil }
        if !unified.isEmpty { onlineError = nil; searchCache[q] = unified }
        searchedQuery = q
        searchingOnline = false
        // 補完検索はスピナーを止めた後に（バッジだけ後から更新）
        let primary: [(title: String, artist: String, duration: Double)] =
            spotify.isEmpty
            ? apple.map { ($0.title, $0.artist, $0.duration) }
            : spotify.map { ($0.title, $0.artist, $0.duration) }
        let extra = await UnifiedSearch.enrichMissing(
            primary: primary, ytm: songs)
        guard !Task.isCancelled,
              q == query.trimmingCharacters(in: .whitespaces) else { return }
        if !extra.isEmpty {
            songs += extra.filter { e in !songs.contains { $0.videoID == e.videoID } }
            unified = UnifiedSearch.merge(query: q, ytm: songs,
                                          itunes: apple, spotify: spotify,
                                          libraryArtists: artists)
            searchCache[q] = unified
            prefetchTop(unified)
        }
        // 最終フォールバック（v0.54）：上位でYTM音源が無い曲だけ
        // SoundCloudを並行検索して紐付ける。表示を遅らせないよう
        // スピナー停止後にバッジだけ後から更新する
        let missing = Array(unified.prefix(12).filter {
            $0.track.streamVideoID == nil && $0.track.soundCloudTrackID == nil
        }.prefix(6))
        guard !missing.isEmpty else { return }
        let scTracks = await withTaskGroup(
            of: SoundCloudService.SCTrack?.self) { group in
            for result in missing {
                group.addTask {
                    await SoundCloudService.searchAndMatch(
                        title: result.track.title, artist: result.track.artist,
                        duration: result.track.duration)
                }
            }
            var out: [SoundCloudService.SCTrack] = []
            for await hit in group {
                if let hit { out.append(hit) }
            }
            return out
        }
        guard !Task.isCancelled,
              q == query.trimmingCharacters(in: .whitespaces),
              !scTracks.isEmpty else { return }
        unified = UnifiedSearch.merge(query: q, ytm: songs,
                                      itunes: apple, spotify: spotify,
                                      libraryArtists: artists,
                                      soundcloud: scTracks)
        searchCache[q] = unified
    }

    /// 上位3曲のストリームURLを間隔を空けて先読みし、タップ→再生を即時にする。
    /// 先頭だけ先頭データを温め、2曲目以降はURL解決のみ（帯域を食わない）。
    /// データセーバー/オフライン時はしない。
    private func prefetchTop(_ results: [UnifiedSearch.Result]) {
        guard !AppSettings.dataSaver, !AppSettings.offlineMode else { return }
        let ids = results.prefix(3).compactMap { $0.track.streamVideoID }
        guard !ids.isEmpty else { return }
        Task(priority: .utility) {
            for (index, videoID) in ids.enumerated() {
                if index > 0 {
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    guard !Task.isCancelled else { return }
                }
                YouTubeService.prefetch(videoID: videoID, warm: index == 0)
            }
        }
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

    /// 「お気に入り」タイルで開くお気に入り一覧
    private var favoritesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("お気に入り").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                Spacer()
                Text("\(library.favorites.count)曲")
                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
            }
            if library.favorites.isEmpty {
                Text("お気に入りはまだありません。曲の長押しメニューから追加できるよ")
                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
                    .padding(.vertical, 12)
            } else {
                ForEach(library.favorites) { track in
                    Button { player.play(track, in: library.favorites) } label: {
                        TrackRow(track: track, isCurrent: player.current == track)
                    }
                    .buttonStyle(.plain)
                    .contextMenu { TrackMenu(track: track) }
                }
            }
        }
        .transition(.opacity)
    }

    private func fetchSuggestions() async {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard q.count >= 1 else { suggestions = []; return }
        try? await Task.sleep(nanoseconds: 250_000_000)
        guard !Task.isCancelled,
              q == query.trimmingCharacters(in: .whitespaces) else { return }
        let found = await YouTubeMusicService.searchSuggestions(query: q)
        guard !Task.isCancelled,
              q == query.trimmingCharacters(in: .whitespaces) else { return }
        suggestions = Array(found.prefix(5))
    }

    private var suggestionsSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(suggestions, id: \.self) { suggestion in
                Button { query = suggestion } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(Theme.sub)
                        Text(suggestion).foregroundStyle(.white).lineLimit(1)
                        Spacer()
                        Image(systemName: "arrow.up.left")
                            .font(.system(size: 12)).foregroundStyle(Theme.sub)
                    }
                    .fullRowHitArea(minHeight: 44)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var lyricsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("歌詞").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
            ForEach(lyricsResults, id: \.track.id) { item in
                Button {
                    saveRecent()
                    player.play(item.track, in: [item.track])
                    if let line = item.line {
                        let target = line.time
                        let id = item.track.id
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 700_000_000)
                            if player.current?.id == id {
                                player.seek(to: max(target - 1, 0))
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 12) {
                        JacketView(track: item.track, size: 44, radius: 5)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.line?.text ?? item.track.title)
                                .foregroundStyle(.white).lineLimit(1)
                            Text("\(item.track.title) ・ \(item.track.artist)")
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.sub).lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "quote.bubble")
                            .foregroundStyle(Theme.sub)
                    }
                    .fullRowHitArea(minHeight: 56)
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// 日本のトップソング（iTunes RSS）。タップで直接再生し、順位順にキュー再生する
    private var chartSection: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("日本のトップソング")
                .font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(chartSongs) { song in
                        Button {
                            playChart(song)
                        } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                ZStack(alignment: .bottomLeading) {
                                    if let url = song.artworkURL {
                                        AsyncImage(url: url) { image in
                                            image.resizable().scaledToFill()
                                        } placeholder: { Theme.card }
                                        .frame(width: 128, height: 128)
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                    } else {
                                        Theme.card.frame(width: 128, height: 128)
                                            .clipShape(RoundedRectangle(cornerRadius: 10))
                                    }
                                    Text("\(song.rank)")
                                        .font(.system(size: 22, weight: .black))
                                        .foregroundStyle(.white)
                                        .shadow(color: .black.opacity(0.7), radius: 4)
                                        .padding(8)
                                }
                                Text(song.title)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(isCurrentChartSong(song)
                                                     ? Theme.green : .white)
                                    .lineLimit(1)
                                Text(song.artist)
                                    .font(.system(size: 12))
                                    .foregroundStyle(Theme.sub).lineLimit(1)
                            }
                            .frame(width: 128, alignment: .leading)
                            .expandedHitArea(6)
                        }
                        .buttonStyle(PressableStyle())
                        .contextMenu {
                            Button { playChart(song) } label: {
                                Label("再生", systemImage: "play.fill")
                            }
                            Button {
                                query = "\(song.title) \(song.artist)"
                            } label: {
                                Label("検索する", systemImage: "magnifyingglass")
                            }
                            Button {
                                library.artistRequest = ArtistRequest(name: song.artist)
                            } label: {
                                Label("アーティストを見る", systemImage: "person")
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollClipDisabled()
        }
    }

    /// トップソングを直接再生する。チャート全体を順位順のキューにし、
    /// 次曲は次の順位の曲になる。音源未解決の曲は再生時に
    /// PlayerManagerがYTMで探して紐付ける。ライブラリに同じ曲があれば
    /// その曲（ダウンロード済み等）を優先する。
    private func playChart(_ song: ChartSong) {
        Haptics.selection()
        let tracks = chartSongs.map(chartTrack)
        guard let tapped = tracks.first(where: {
            $0.title == song.title && $0.artist == song.artist
        }) else { return }
        player.play(tapped, in: tracks)
    }

    private func chartTrack(_ song: ChartSong) -> Track {
        if let existing = library.tracks.first(where: {
            $0.title.localizedCaseInsensitiveCompare(song.title) == .orderedSame
                && $0.artist.localizedCaseInsensitiveCompare(song.artist) == .orderedSame
        }) {
            return existing
        }
        var track = Track(title: song.title, artist: song.artist)
        track.artworkURLString = song.artworkURL?.absoluteString
        return track
    }

    private func isCurrentChartSong(_ song: ChartSong) -> Bool {
        guard let current = player.current else { return false }
        return current.title.localizedCaseInsensitiveCompare(song.title) == .orderedSame
            && current.artist.localizedCaseInsensitiveCompare(song.artist) == .orderedSame
    }

    private var categoryTiles: some View {
        let cats: [(String, Color)] = [
            ("J-Pop", Color(red: 0.14, green: 0.56, blue: 0.81)),
            ("バラード", Color(red: 0.47, green: 0.07, blue: 0.70)),
            ("ロック", Color(red: 0.88, green: 0.20, blue: 0.00)),
            ("お気に入り", Color(red: 0.08, green: 0.54, blue: 0.16)),
            ("アニメ", Color(red: 0.85, green: 0.35, blue: 0.55)),
            ("ヒップホップ", Color(red: 0.55, green: 0.35, blue: 0.10)),
            ("K-Pop", Color(red: 0.65, green: 0.20, blue: 0.75)),
            ("洋楽", Color(red: 0.10, green: 0.55, blue: 0.55)),
            ("クラシック", Color(red: 0.35, green: 0.30, blue: 0.55)),
            ("ジャズ", Color(red: 0.60, green: 0.45, blue: 0.15)),
        ]
        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)],
                         spacing: 12) {
            ForEach(cats, id: \.0) { name, color in
                Button {
                    if name == "お気に入り" {
                        withAnimation(.easeOut(duration: 0.25)) { showFavorites.toggle() }
                    } else {
                        showFavorites = false
                        query = name
                    }
                } label: {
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
        Button { Haptics.selection(); player.playNext(track) } label: {
            Label("次に再生", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        Button { Haptics.selection(); player.addToQueue(track) } label: {
            Label("キューに追加", systemImage: "text.append")
        }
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
        Button { Haptics.light(); library.toggleLike(track) } label: {
            Label(track.liked ? "お気に入りから外す" : "お気に入りに追加", systemImage: "heart")
        }
        Menu {
            ForEach(library.sortedPlaylists) { playlist in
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
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var showPlaylistImporter = false
    @State private var exportFile: BackupFile? = nil
    @State private var shareStatus = ""
    @State private var editTrack: Track? = nil
    @State private var showSettings = false
    @AppStorage("librarySort") private var sortRaw = "recent"
    @AppStorage("libraryGrid") private var gridMode = false

    private var shownTracks: [Track] {
        let base: [Track]
        switch chip {
        case "お気に入り": base = library.favorites
        case "最近追加": base = library.recentlyAdded
        default: base = library.tracks
        }
        switch sortRaw {
        case "title":
            return base.sorted {
                $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        case "artist":
            return base.sorted {
                let c = $0.artist.localizedStandardCompare($1.artist)
                if c != .orderedSame { return c == .orderedAscending }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        case "plays":
            return base.sorted { $0.playCount > $1.playCount }
        default:
            return base.sorted { $0.addedAt > $1.addedAt }
        }
    }

    private var artistNames: [String] {
        Array(Set(library.tracks.map(\.artist).filter { !$0.isEmpty })).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
    }
    private var albumKeys: [(artist: String, album: String)] {
        var seen = Set<String>()
        var out: [(String, String)] = []
        for track in library.tracks where !track.album.isEmpty {
            let key = track.artist + "\u{1}" + track.album
            if seen.insert(key).inserted { out.append((track.artist, track.album)) }
        }
        return out.sorted {
            $0.1.localizedStandardCompare($1.1) == .orderedAscending
        }.map { (artist: $0.0, album: $0.1) }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            // 曲行スワイプアクションのためListを使う（見た目はplainで従来通り）
            List {
                headerRow.id("tabTop")
                    .plainRow()
                chips
                    .plainRow()
                if chip == "プレイリスト" {
                    playlistRows
                } else if chip == "アーティスト" {
                    artistRows
                } else if chip == "アルバム" {
                    albumRows
                } else if gridMode {
                    gridRow
                    if shownTracks.isEmpty {
                        EmptyStateView(title: library.tracks.isEmpty ? "まだ曲がありません" : "ここには曲がありません")
                            .plainRow()
                    }
                } else {
                    ForEach(shownTracks) { track in
                        Button { player.play(track, in: shownTracks) } label: {
                            TrackRow(track: track, isCurrent: player.current == track)
                        }
                        .buttonStyle(.plain)
                        .plainRow()
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            // フルスワイプ=次に再生、途中で止めてタップ=キューに追加
                            Button {
                                Haptics.selection()
                                player.playNext(track)
                            } label: {
                                Label("次に再生", systemImage: "text.line.first.and.arrowtriangle.forward")
                            }
                            .tint(Theme.green)
                            Button {
                                Haptics.selection()
                                player.addToQueue(track)
                            } label: {
                                Label("キューに追加", systemImage: "text.append")
                            }
                            .tint(Color(red: 0.35, green: 0.35, blue: 0.38))
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                Haptics.medium()
                                library.delete(track)
                            } label: {
                                Label("削除", systemImage: "trash")
                            }
                            .tint(.red)
                            Button {
                                Haptics.light()
                                library.toggleLike(track)
                            } label: {
                                Label(track.liked ? "お気に入りから外す" : "お気に入り",
                                      systemImage: track.liked ? "heart.slash" : "heart")
                            }
                            .tint(.pink)
                        }
                        .contextMenu {
                            TrackMenu(track: track)
                            Button { editTrack = track } label: {
                                Label("曲を編集", systemImage: "pencil")
                            }
                        }
                    }
                    if shownTracks.isEmpty {
                        EmptyStateView(title: library.tracks.isEmpty ? "まだ曲がありません" : "ここには曲がありません")
                            .plainRow()
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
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
            .alert("新しいフォルダ", isPresented: $showNewFolder) {
                TextField("名前", text: $newFolderName)
                Button("キャンセル", role: .cancel) { newFolderName = "" }
                Button("作成") {
                    if !newFolderName.isEmpty { library.createFolder(name: newFolderName) }
                    newFolderName = ""
                }
            }
            .fileImporter(isPresented: $showPlaylistImporter,
                          allowedContentTypes: [.json],
                          allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let url = urls.first {
                    do {
                        let imported = try PlaylistShare.importFile(url: url,
                                                                    library: library)
                        shareStatus = "「\(imported.playlistName)」を取り込んだよ"
                            + "（紐付け\(imported.matched)曲"
                            + (imported.addedStreaming > 0
                               ? "・ストリーミング追加\(imported.addedStreaming)曲" : "")
                            + (imported.skipped > 0
                               ? "・音源なしで\(imported.skipped)曲スキップ" : "")
                            + "）"
                        Haptics.success()
                    } catch {
                        shareStatus = "取り込みに失敗：\(error.localizedDescription)"
                        Haptics.error()
                    }
                }
            }
            .sheet(item: $exportFile) { file in
                ShareSheet(items: [file.url])
            }
            .sheet(item: $editTrack) { track in
                TrackEditView(track: track)
                    .environmentObject(library)
                    .environmentObject(player)
            }
            .navigationDestination(isPresented: $showSettings) { SettingsView() }
            .onReceive(NotificationCenter.default.publisher(
                for: .myMusicTabReselect)) { note in
                if (note.object as? Int) == 1 {
                    withAnimation { proxy.scrollTo("tabTop", anchor: .top) }
                }
            }
            }
        }
    }

    private var headerRow: some View {
        // 注意：Listの1行にスタイル未指定のボタンが複数あると、
        // どれを押しても全ボタンが同時発火する（設定と＋が競合した原因）。
        // 全ボタンに.buttonStyle(.borderless)を付け、ヒット領域も重ねない。
        HStack(spacing: 4) {
            Text("ライブラリ")
                .font(.system(size: 24, weight: .bold)).tracking(-0.3)
                .foregroundStyle(.white)
            Spacer()
            Menu {
                ForEach([("recent", "最近追加"), ("title", "タイトル"),
                         ("artist", "アーティスト"), ("plays", "再生回数")],
                        id: \.0) { value, label in
                    Button { sortRaw = value } label: {
                        Label(label, systemImage: sortRaw == value
                              ? "checkmark" : "arrow.up.arrow.down")
                    }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            Button {
                Haptics.selection()
                gridMode.toggle()
            } label: {
                Image(systemName: gridMode ? "list.bullet" : "square.grid.2x2")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            Button { showSettings = true } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            Button { showNewPlaylist = true } label: {
                Image(systemName: "plus")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
        }
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(["すべて", "プレイリスト", "お気に入り", "最近追加", "アーティスト", "アルバム"], id: \.self) { name in
                    ChipView(name: name, selected: chip == name) { chip = name }
                }
            }
        }
        .padding(.vertical, 8)
    }

    /// グリッド表示（2列カード）
    private var gridRow: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 14),
                            GridItem(.flexible(), spacing: 14)],
                  spacing: 16) {
            ForEach(shownTracks) { track in
                Button { player.play(track, in: shownTracks) } label: {
                    VStack(alignment: .leading, spacing: 7) {
                        JacketView(track: track, size: 160, radius: 10, flexible: true)
                            .aspectRatio(1, contentMode: .fit)
                        Text(track.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(player.current == track ? Theme.green : .white)
                            .lineLimit(1)
                        Text(track.artist)
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.sub).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .expandedHitArea(4)
                }
                .buttonStyle(PressableStyle())
                .contextMenu { TrackMenu(track: track) }
            }
        }
        .plainRow()
    }

    @ViewBuilder
    private var artistRows: some View {
        if artistNames.isEmpty && library.followedArtists.isEmpty {
            EmptyStateView(title: "アーティストはまだいません")
                .plainRow()
        }
        ForEach(artistNames, id: \.self) { name in
            Button { library.artistRequest = ArtistRequest(name: name) } label: {
                HStack(spacing: 12) {
                    if let track = library.tracks.first(where: { $0.artist == name }) {
                        JacketView(track: track, size: 52, radius: 26)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).foregroundStyle(.white).lineLimit(1)
                        Text("\(library.tracks.filter { $0.artist == name }.count)曲")
                            .font(.system(size: 13)).foregroundStyle(Theme.sub)
                    }
                    Spacer()
                    if library.followedArtists.first(where: { $0.name == name })?
                        .newAlbumName != nil {
                        Text("新着")
                            .font(.system(size: 10, weight: .bold))
                            .padding(.horizontal, 6).frame(height: 18)
                            .background(Theme.green).foregroundStyle(.black)
                            .clipShape(Capsule())
                    }
                    if library.isFollowing(name) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Theme.green)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13)).foregroundStyle(Theme.sub)
                }
                .frame(minHeight: 60)
                .expandedHitArea(horizontal: 8, vertical: 4)
            }
            .buttonStyle(.plain)
            .plainRow()
        }
    }

    @ViewBuilder
    private var albumRows: some View {
        if albumKeys.isEmpty {
            EmptyStateView(title: "アルバムはまだありません")
                .plainRow()
        }
        ForEach(Array(albumKeys.enumerated()), id: \.offset) { _, key in
            Button {
                library.albumRequest = AlbumRequest(artist: key.artist, album: key.album)
            } label: {
                HStack(spacing: 12) {
                    if let track = library.tracks.first(where: {
                        $0.album == key.album && $0.artist == key.artist
                    }) {
                        JacketView(track: track, size: 52, radius: 5)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(key.album).foregroundStyle(.white).lineLimit(1)
                        Text(key.artist)
                            .font(.system(size: 13)).foregroundStyle(Theme.sub)
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13)).foregroundStyle(Theme.sub)
                }
                .frame(minHeight: 60)
                .expandedHitArea(horizontal: 8, vertical: 4)
            }
            .buttonStyle(.plain)
            .plainRow()
        }
    }

    @ViewBuilder
    private var playlistRows: some View {
        // お気に入り（固定）。Listのシェブロンを出さないため不可視リンクを背景に置く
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
        .background {
            NavigationLink("") {
                LikedSongsView()
            }
            .opacity(0)
        }
        .plainRow()
        // フォルダ
        ForEach(library.folders) { folder in
            HStack(spacing: 12) {
                ZStack {
                    Color.white.opacity(0.12)
                    Image(systemName: "folder.fill").foregroundStyle(.white)
                }
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                VStack(alignment: .leading, spacing: 2) {
                    Text(folder.name).foregroundStyle(.white)
                    Text("\(library.playlists(in: folder).count)個のプレイリスト")
                        .font(.system(size: 13)).foregroundStyle(Theme.sub)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.sub)
            }
            .frame(minHeight: 64)
            .expandedHitArea(horizontal: 8, vertical: 4)
            .background {
                NavigationLink("") { FolderDetailView(folder: folder) }
                    .opacity(0)
            }
            .plainRow()
            .contextMenu {
                Button(role: .destructive) { library.deleteFolder(folder) } label: {
                    Label("フォルダを削除（中のプレイリストは残る）", systemImage: "trash")
                }
            }
        }
        ForEach(library.unfiledPlaylists) { playlist in
            PlaylistRowView(playlist: playlist,
                            onExport: { exportPlaylist(playlist) },
                            onBlend: { other in
                                PlaylistShare.blend(playlist, other, library: library)
                                shareStatus = "Blendを作ったよ"
                                Haptics.success()
                            })
                .plainRow()
        }
        // フォルダ作成・プレイリスト取り込み（共同編集の代替）
        HStack(spacing: 12) {
            Button { showNewFolder = true } label: {
                Label("フォルダを作る", systemImage: "folder.badge.plus")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).frame(height: 40)
                    .background(Color.white.opacity(0.12), in: Capsule())
            }
            Button { showPlaylistImporter = true } label: {
                Label("プレイリストを取り込む", systemImage: "square.and.arrow.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).frame(height: 40)
                    .background(Color.white.opacity(0.12), in: Capsule())
            }
            Spacer()
        }
        .plainRow()
        if !shareStatus.isEmpty {
            Text(shareStatus)
                .font(.system(size: 13)).foregroundStyle(Theme.sub)
                .plainRow()
        }
    }

    private func exportPlaylist(_ playlist: Playlist) {
        do {
            exportFile = BackupFile(
                url: try PlaylistShare.exportFile(playlist: playlist, library: library))
        } catch {
            shareStatus = "書き出しに失敗：\(error.localizedDescription)"
            Haptics.error()
        }
    }
}

/// プレイリスト1行（ライブラリ/フォルダ詳細で共通）
struct PlaylistRowView: View {
    @EnvironmentObject var library: LibraryStore
    let playlist: Playlist
    var onExport: () -> Void = {}
    var onBlend: (Playlist) -> Void = { _ in }

    var body: some View {
        HStack(spacing: 12) {
            PlaylistCoverView(playlist: playlist)
            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.name).foregroundStyle(.white)
                Text("\(playlist.trackIDs.count)曲")
                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
            }
            Spacer()
            if playlist.pinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.green)
            }
        }
        .frame(minHeight: 64)
        .expandedHitArea(horizontal: 8, vertical: 4)
        .background {
            NavigationLink("") {
                PlaylistDetailView(title: playlist.name,
                                   tracks: library.tracks(in: playlist),
                                   playlist: playlist)
            }
            .opacity(0)
        }
        .contextMenu {
            PlaylistMenuItems(playlist: playlist,
                              onExport: onExport, onBlend: onBlend)
        }
    }
}

/// プレイリストの長押しメニュー（ピン/書き出し/Blend/フォルダ移動/削除）
struct PlaylistMenuItems: View {
    @EnvironmentObject var library: LibraryStore
    let playlist: Playlist
    var onExport: () -> Void = {}
    var onBlend: (Playlist) -> Void = { _ in }

    var body: some View {
        Button {
            if !library.togglePin(playlist) { Haptics.error() }
        } label: {
            Label(playlist.pinned ? "ピン留めを外す" : "ピン留めする（最大4件）",
                  systemImage: playlist.pinned ? "pin.slash" : "pin")
        }
        Button { onExport() } label: {
            Label("書き出す（共有用ファイル）", systemImage: "square.and.arrow.up")
        }
        Menu {
            ForEach(library.playlists.filter { $0.id != playlist.id }) { other in
                Button(other.name) { onBlend(other) }
            }
        } label: {
            Label("Blendを作る（混ぜる相手を選ぶ）", systemImage: "person.2")
        }
        Menu {
            Button("フォルダなし") { library.movePlaylist(playlist, toFolder: nil) }
            ForEach(library.folders) { folder in
                Button(folder.name) {
                    library.movePlaylist(playlist, toFolder: folder.id)
                }
            }
        } label: {
            Label("フォルダへ移動", systemImage: "folder")
        }
        Button(role: .destructive) { library.deletePlaylist(playlist) } label: {
            Label("プレイリストを削除", systemImage: "trash")
        }
    }
}

/// フォルダ詳細：中のプレイリスト一覧＋このフォルダへ新規作成
struct FolderDetailView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: PlayerManager
    let folder: PlaylistFolder
    @State private var showNewPlaylist = false
    @State private var newPlaylistName = ""
    @State private var exportFile: BackupFile? = nil
    @State private var shareStatus = ""

    var body: some View {
        List {
            ForEach(library.playlists(in: folder)) { playlist in
                PlaylistRowView(playlist: playlist,
                                onExport: { exportPlaylist(playlist) },
                                onBlend: { other in
                                    PlaylistShare.blend(playlist, other,
                                                        library: library)
                                    shareStatus = "Blendを作ったよ"
                                    Haptics.success()
                                })
                    .plainRow()
            }
            if library.playlists(in: folder).isEmpty {
                EmptyStateView(title: "このフォルダはまだ空だよ")
                    .plainRow()
            }
            if !shareStatus.isEmpty {
                Text(shareStatus)
                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
                    .plainRow()
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(ScreenBackground())
        .navigationTitle(folder.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { showNewPlaylist = true } label: {
                        Label("このフォルダにプレイリストを作る", systemImage: "plus")
                    }
                    Button(role: .destructive) { library.deleteFolder(folder) } label: {
                        Label("フォルダを削除（中は残る）", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .alert("新しいプレイリスト", isPresented: $showNewPlaylist) {
            TextField("名前", text: $newPlaylistName)
            Button("キャンセル", role: .cancel) { newPlaylistName = "" }
            Button("作成") {
                if !newPlaylistName.isEmpty {
                    library.createPlaylist(name: newPlaylistName, folderID: folder.id)
                }
                newPlaylistName = ""
            }
        }
        .sheet(item: $exportFile) { file in
            ShareSheet(items: [file.url])
        }
    }

    private func exportPlaylist(_ playlist: Playlist) {
        do {
            exportFile = BackupFile(
                url: try PlaylistShare.exportFile(playlist: playlist, library: library))
        } catch {
            shareStatus = "書き出しに失敗：\(error.localizedDescription)"
            Haptics.error()
        }
    }
}

extension View {
    /// Listの行を従来のScrollView見た目に寄せる
    func plainRow() -> some View {
        listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
    }
}

struct PlaylistDetailView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: PlayerManager
    let title: String
    let tracks: [Track]
    var playlist: Playlist? = nil
    var isFavorites: Bool = false
    @State private var editMode: EditMode = .inactive
    @AppStorage("enhanceEnabled") private var enhanceEnabled = true
    @State private var enhanceSuggestions: [Track] = []

    /// 再生キュー：プレイリスト曲＋（おすすめONなら）おすすめ曲を続きに
    private var playQueue: [Track] {
        guard playlist != nil, enhanceEnabled, !enhanceSuggestions.isEmpty
        else { return currentTracks }
        let keys = Set(currentTracks.map(RecommendationService.trackKey))
        return currentTracks + enhanceSuggestions.filter {
            !keys.contains(RecommendationService.trackKey($0))
        }
    }

    /// 並び替え・削除・お気に入り解除を即反映するため、実データから引く
    private var currentTracks: [Track] {
        if let playlist { return library.tracks(in: playlist) }
        if isFavorites { return library.favorites }
        return tracks
    }

    var body: some View {
        List {
            header
                .plainRow()
            ForEach(currentTracks) { track in
                Button { if editMode != .active { player.play(track, in: playQueue) } } label: {
                    TrackRow(track: track, isCurrent: player.current == track)
                }
                .buttonStyle(.plain)
                .plainRow()
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    Button {
                        Haptics.selection()
                        player.playNext(track)
                    } label: {
                        Label("次に再生", systemImage: "text.line.first.and.arrowtriangle.forward")
                    }
                    .tint(Theme.green)
                    Button {
                        Haptics.selection()
                        player.addToQueue(track)
                    } label: {
                        Label("キューに追加", systemImage: "text.append")
                    }
                    .tint(Color(red: 0.35, green: 0.35, blue: 0.38))
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if let playlist {
                        Button(role: .destructive) {
                            Haptics.medium()
                            library.removeFromPlaylist(track, playlist: playlist)
                        } label: {
                            Label("プレイリストから外す", systemImage: "minus.circle")
                        }
                        .tint(.red)
                    } else if isFavorites {
                        Button(role: .destructive) {
                            Haptics.medium()
                            library.toggleLike(track)
                        } label: {
                            Label("お気に入りから外す", systemImage: "heart.slash")
                        }
                        .tint(.red)
                    }
                }
                .contextMenu {
                    TrackMenu(track: track)
                    if let playlist {
                        Button(role: .destructive) {
                            library.removeFromPlaylist(track, playlist: playlist)
                        } label: { Label("プレイリストから外す", systemImage: "minus.circle") }
                    }
                }
            }
            .onMove { source, destination in
                guard let playlist else { return }
                Haptics.medium()
                library.moveInPlaylist(playlist, from: source, to: destination)
            }
            if let playlist {
                PlaylistEnhanceSection(playlist: playlist,
                                      enhanceEnabled: $enhanceEnabled,
                                      suggestions: $enhanceSuggestions)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(ScreenBackground())
        .navigationBarTitleDisplayMode(.inline)
        .environment(\.editMode, $editMode)
        .toolbar {
            if playlist != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(editMode == .active ? "完了" : "並び替え") {
                        Haptics.medium()
                        withAnimation {
                            editMode = editMode == .active ? .inactive : .active
                        }
                    }
                    .disabled(currentTracks.count < 2)
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let first = currentTracks.first {
                JacketView(track: first, size: 220, radius: 8)
                    .shadow(color: .black.opacity(0.5), radius: 20, y: 10)
                    .frame(maxWidth: .infinity)
            }
            Text(title)
                .font(.system(size: 28, weight: .bold)).tracking(-0.3)
                .foregroundStyle(.white)
            Text("\(currentTracks.count)曲 ・ \(totalText)")
                .font(.system(size: 13))
                .foregroundStyle(Theme.sub)
            HStack(spacing: 20) {
                Button {
                    Haptics.selection()
                    player.shuffle = true
                    if let first = currentTracks.randomElement() {
                        player.play(first, in: playQueue)
                    }
                } label: {
                    Image(systemName: "shuffle")
                        .font(.system(size: 22))
                        .foregroundStyle(player.shuffle ? Theme.green : .white)
                        .frame(width: 44, height: 44).expandedHitArea(8)
                }
                .disabled(currentTracks.isEmpty)
                Spacer()
                Button {
                    Haptics.light()
                    if let first = currentTracks.first {
                        player.play(first, in: playQueue)
                    }
                } label: {
                    ZStack {
                        Circle().fill(Theme.green).frame(width: 56, height: 56)
                        Image(systemName: "play.fill")
                            .font(.system(size: 22)).foregroundStyle(.black)
                    }
                    .expandedHitArea(8)
                }
                .disabled(currentTracks.isEmpty)
            }
        }
        .padding(.bottom, 8)
    }

    private var totalText: String {
        let total = Int(currentTracks.reduce(0) { $0 + $1.duration })
        return "\(total / 60)分"
    }
}

// MARK: - 取り込み
struct ImportView: View {
    @EnvironmentObject var library: LibraryStore
    @ObservedObject private var pipeline = ImportPipeline.shared
    @State private var showPicker = false
    @State private var youtubeURL = ""
    @State private var pendingImportURLs: [URL] = []
    @State private var pendingLyricsURLs: [URL] = []
    @State private var showMetadataChoice = false

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("取り込み").id("tabTop")
                        .font(.system(size: 24, weight: .bold)).tracking(-0.3)
                        .foregroundStyle(.white)

                    Button { showPicker = true } label: {
                        HStack {
                            Image(systemName: "folder")
                            VStack(alignment: .leading, spacing: 2) {
                                Text("ファイルから取り込む").font(.system(size: 16, weight: .semibold))
                                Text("MP3 / M4A / WAV / LRC（タグ・歌詞を取り込むか選べる）")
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
                            HStack(spacing: 12) {
                                Text(error).font(.system(size: 13)).foregroundStyle(.red)
                                Spacer(minLength: 0)
                                if !youtubeURL.isEmpty {
                                    Button("再試行") {
                                        Task { await pipeline.startYouTube(urlString: youtubeURL) }
                                    }
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 14)
                                    .frame(height: 36)
                                    .background(.white, in: Capsule())
                                    .expandedHitArea(horizontal: 4, vertical: 6)
                                    .disabled(pipeline.isBusy)
                                }
                            }
                        }
                    }
                    .padding(16)
                    .background(Theme.card)
                    .clipShape(RoundedRectangle(cornerRadius: 14))

                    if pipeline.pendingTrack != nil && !pipeline.isBusy {
                        Button { pipeline.requestConfirm() } label: {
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
                        Text("\(pipeline.autoAddedCount)曲をライブラリに追加したよ")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.sub)
                    }
                }
                .padding(.horizontal, 16)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(ScreenBackground())
            .navigationBarHidden(true)
            .onReceive(NotificationCenter.default.publisher(
                for: .myMusicTabReselect)) { note in
                if (note.object as? Int) == 2 {
                    withAnimation { proxy.scrollTo("tabTop", anchor: .top) }
                }
            }
            .confirmationDialog("タグ情報・歌詞を取り込みますか？",
                                isPresented: $showMetadataChoice,
                                titleVisibility: .visible) {
                Button("取り込む") { startPendingImport(includeMetadata: true) }
                Button("取り込まない（高速）") { startPendingImport(includeMetadata: false) }
                Button("キャンセル", role: .cancel) {
                    pendingImportURLs = []
                    pendingLyricsURLs = []
                }
            } message: {
                Text("ファイルに入ってるジャケ写・タグや、一緒に選んだ歌詞ファイルはどちらでも取り込むよ。取り込まない（高速）は、軽量化などの追加処理をせずそのまま読み込むよ")
            }
            .fileImporter(isPresented: $showPicker,
                          allowedContentTypes: [.audio, .mp3, .mpeg4Audio, .wav,
                                                UTType(filenameExtension: "lrc") ?? .plainText],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result {
                    let audio = library.copyImportFiles(urls)
                    if !audio.isEmpty {
                        pendingImportURLs = audio
                        pendingLyricsURLs = urls
                            .filter { $0.pathExtension.lowercased() == "lrc" }
                            .map { library.documentsURL
                                .appendingPathComponent($0.lastPathComponent) }
                        showMetadataChoice = true
                    }
                }
            }
            }
        }
    }
    private func startPendingImport(includeMetadata: Bool) {
        let audio = pendingImportURLs
        let lyrics = pendingLyricsURLs
        pendingImportURLs = []
        pendingLyricsURLs = []
        guard !audio.isEmpty else { return }
        Task {
            await pipeline.startFiles(audio, library: library,
                                      includeMetadata: includeMetadata,
                                      lyricsURLs: lyrics)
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
                            let saved = await pipeline.finalize(library: library)
                            if saved != nil { Haptics.success() } else { Haptics.error() }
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
    @EnvironmentObject var player: PlayerManager
    @AppStorage("compressOnImport") private var compressOnImport = true
    @AppStorage("volumeNormalizeEnabled") private var volumeNormalize = true
    @AppStorage("volumeNormalizeStrength") private var volumeStrength = 1
    @AppStorage("keepOriginalFile") private var keepOriginal = false
    @State private var compressing = false
    @State private var compressStatus = ""
    @State private var backupFile: BackupFile? = nil
    @State private var showRestorePicker = false
    @State private var backupStatus = ""
    @AppStorage("lastLibraryBackupAt") private var lastBackupAt: Double = 0
    @AppStorage("crossfadeSeconds") private var crossfadeSeconds: Double = 0
    @AppStorage("gaplessEnabled") private var gapless = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                playbackCard
                Phase3SettingsCards()
                compressionCard
                volumeCard
                SpotifySettingsCard()
                backupCard
                VStack(alignment: .leading, spacing: 6) {
                    Text("再生開始の計測")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                    Text(player.timingLog.isEmpty ? "まだ計測なし（曲を再生すると出る）" : player.timingLog)
                        .font(.system(size: 13)).foregroundStyle(Theme.sub)
                    Text("再生診断")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                        .padding(.top, 8)
                    Text(player.diagnosticLog.isEmpty ? "まだ記録なし" : player.diagnosticLog)
                        .font(.system(size: 13)).foregroundStyle(Theme.sub)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(ScreenBackground())
        .navigationTitle("設定")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var playbackCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("再生")
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
            Toggle("Autoplay（キューが終わったら似た曲を続ける）",
                   isOn: $player.autoplayEnabled)
                .font(.system(size: 14)).foregroundStyle(.white)
                .tint(Theme.green).frame(minHeight: 44)
            Toggle("プライベートセッション（履歴に残さない）",
                   isOn: $library.privateSession)
                .font(.system(size: 14)).foregroundStyle(.white)
                .tint(Theme.green).frame(minHeight: 44)
            Toggle("ギャップレス（次曲を先読みして曲間を詰める）",
                   isOn: $gapless)
                .font(.system(size: 14)).foregroundStyle(.white)
                .tint(Theme.green).frame(minHeight: 44)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("クロスフェード")
                        .font(.system(size: 14)).foregroundStyle(.white)
                    Spacer()
                    Text(crossfadeSeconds < 0.5
                         ? "オフ"
                         : "\(Int(crossfadeSeconds.rounded()))秒")
                        .font(.system(size: 13)).foregroundStyle(Theme.sub)
                }
                Slider(value: $crossfadeSeconds, in: 0...12, step: 1)
                    .tint(Theme.green)
                Text("曲の終わりと次の曲の始まりを重ねてつなぐよ")
                    .font(.system(size: 12)).foregroundStyle(Theme.sub)
            }
            .frame(minHeight: 44)
            if player.sleepTimerActive {
                HStack {
                    Text(player.sleepAtTrackEnd
                         ? "スリープタイマー：曲が終わったら止まる"
                         : "スリープタイマー作動中")
                        .font(.system(size: 13)).foregroundStyle(Theme.sub)
                    Spacer()
                    Button("消す") { player.setSleepTimer(minutes: nil) }
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Theme.green)
                        .expandedHitArea(horizontal: 12, vertical: 12)
                }
            }
        }
        .padding(16)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var volumeCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("音量")
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
            Toggle("音量を揃える", isOn: $volumeNormalize)
                .font(.system(size: 14)).foregroundStyle(.white).tint(Theme.green).frame(minHeight: 44)
                .onChange(of: volumeNormalize) { _, _ in player.refreshVolumeGain() }
            if volumeNormalize {
                Picker("ブーストの強さ", selection: $volumeStrength) {
                    Text("弱").tag(0)
                    Text("標準").tag(1)
                    Text("強").tag(2)
                }
                .pickerStyle(.segmented)
                .onChange(of: volumeStrength) { _, _ in player.refreshVolumeGain() }
            }
            Text(player.current == nil
                 ? "曲ごとの音量差を揃えて、全体を持ち上げるよ"
                 : String(format: "現在の曲のゲイン：%+.1fdB", player.currentGainDB))
                .font(.system(size: 13)).foregroundStyle(Theme.sub)
        }
        .padding(16)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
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
