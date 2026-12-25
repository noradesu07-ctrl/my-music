import SwiftUI

/// iTunes候補をYouTube Musicで探して再生する共通ヘルパー
@MainActor
enum CandidatePlayer {
    static func play(_ candidate: MetadataCandidate, player: PlayerManager) async -> Bool {
        let query = "\(candidate.artist) \(candidate.title)"
        guard let songs = try? await YouTubeMusicService.searchSongs(query: query),
              let first = songs.first else { return false }
        var track = first.track
        if track.album.isEmpty { track.album = candidate.album }
        track.itunesTrackID = candidate.trackId
        if track.artworkURLString == nil {
            track.artworkURLString = candidate.artworkURL?.absoluteString
        }
        player.play(track, in: [track])
        return true
    }

    /// 候補一覧を全部ストリーミング曲に解決して再生（アルバム再生用）
    static func playAll(_ candidates: [MetadataCandidate],
                        player: PlayerManager) async -> Bool {
        var tracks: [Track] = []
        for candidate in candidates.prefix(30) {
            let query = "\(candidate.artist) \(candidate.title)"
            if let songs = try? await YouTubeMusicService.searchSongs(query: query),
               let first = songs.first {
                var track = first.track
                if track.album.isEmpty { track.album = candidate.album }
                track.itunesTrackID = candidate.trackId
                tracks.append(track)
            }
        }
        guard let first = tracks.first else { return false }
        player.play(first, in: tracks)
        return true
    }
}

// MARK: - アーティストページ
struct ArtistPageView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: PlayerManager
    let name: String
    @State private var albums: [AlbumInfo] = []
    @State private var popular: [MetadataCandidate] = []
    @State private var loading = true
    @State private var playingTitle: String? = nil

    private var libraryTracks: [Track] {
        library.tracks.filter { $0.artist == name }
            .sorted { $0.playCount > $1.playCount }
    }
    private var followed: FollowedArtist? {
        library.followedArtists.first { $0.name == name }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                header
                if !libraryTracks.isEmpty {
                    sectionTitle("ライブラリの曲")
                    ForEach(libraryTracks.prefix(10)) { track in
                        Button { player.play(track, in: libraryTracks) } label: {
                            TrackRow(track: track, isCurrent: player.current == track)
                        }
                        .buttonStyle(.plain)
                        .contextMenu { TrackMenu(track: track) }
                    }
                }
                if loading {
                    HStack(spacing: 8) {
                        ProgressView().tint(.white)
                        Text("読み込み中…").font(.system(size: 13))
                            .foregroundStyle(Theme.sub)
                    }
                } else {
                    if !popular.isEmpty {
                        sectionTitle("人気曲")
                        ForEach(Array(popular.prefix(5).enumerated()),
                                id: \.element.id) { index, candidate in
                            candidateRow(candidate, rank: index + 1)
                        }
                    }
                    if !albums.isEmpty {
                        sectionTitle("アルバム")
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 14),
                                            GridItem(.flexible(), spacing: 14)],
                                  spacing: 16) {
                            ForEach(albums) { album in
                                Button {
                                    library.albumRequest = AlbumRequest(
                                        artist: name, album: album.name,
                                        artworkURLString: album.artworkURL?.absoluteString)
                                } label: {
                                    VStack(alignment: .leading, spacing: 7) {
                                        artwork(url: album.artworkURL)
                                        Text(album.name)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(.white).lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        Text([album.year.map(String.init),
                                              album.trackCount.map { "\($0)曲" }]
                                            .compactMap { $0 }.joined(separator: " ・ "))
                                            .font(.system(size: 12))
                                            .foregroundStyle(Theme.sub)
                                        if followed?.newAlbumName == album.name {
                                            Text("新着")
                                                .font(.system(size: 10, weight: .bold))
                                                .padding(.horizontal, 6).frame(height: 18)
                                                .background(Theme.green)
                                                .foregroundStyle(.black)
                                                .clipShape(Capsule())
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .expandedHitArea(4)
                                }
                                .buttonStyle(PressableStyle())
                            }
                        }
                    }
                    if popular.isEmpty && albums.isEmpty && libraryTracks.isEmpty {
                        Text("このアーティストの情報が見つかりませんでした")
                            .font(.system(size: 13)).foregroundStyle(Theme.sub)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 32)
        }
        .background(ScreenBackground())
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .onAppear { library.markNewReleaseSeen(name) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let track = libraryTracks.first {
                JacketView(track: track, size: 160, radius: 80)
                    .frame(maxWidth: .infinity)
            } else if let url = albums.first?.artworkURL {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: { Theme.card }
                .frame(width: 160, height: 160)
                .clipShape(Circle())
                .frame(maxWidth: .infinity)
            }
            Text(name)
                .font(.system(size: 28, weight: .bold)).tracking(-0.3)
                .foregroundStyle(.white)
            HStack(spacing: 12) {
                Button {
                    Haptics.light()
                    library.toggleFollow(name)
                } label: {
                    Text(library.isFollowing(name) ? "フォロー中" : "フォローする")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(library.isFollowing(name) ? Theme.green : .white)
                        .padding(.horizontal, 16).frame(height: 36)
                        .overlay(Capsule().stroke(
                            library.isFollowing(name) ? Theme.green : Color.white.opacity(0.5),
                            lineWidth: 1))
                        .expandedHitArea(horizontal: 4, vertical: 6)
                }
                .buttonStyle(PressableStyle())
                if library.isFollowing(name) {
                    Text("新着が出たらホームで知らせるよ")
                        .font(.system(size: 12)).foregroundStyle(Theme.sub)
                }
                Spacer()
                Button {
                    Haptics.light()
                    if let first = libraryTracks.first {
                        player.play(first, in: libraryTracks)
                    } else if let candidate = popular.first {
                        playCandidate(candidate)
                    }
                } label: {
                    ZStack {
                        Circle().fill(Theme.green).frame(width: 52, height: 52)
                        Image(systemName: "play.fill")
                            .font(.system(size: 20)).foregroundStyle(.black)
                    }
                    .expandedHitArea(6)
                }
                .buttonStyle(PressableStyle())
                .disabled(libraryTracks.isEmpty && popular.isEmpty)
            }
        }
        .padding(.top, 8)
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.system(size: 19, weight: .bold)).tracking(-0.3)
            .foregroundStyle(.white)
    }

    private func artwork(url: URL?) -> some View {
        Group {
            if let url {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: { Theme.card }
            } else {
                ZStack {
                    Theme.card
                    Image(systemName: "music.note").foregroundStyle(Theme.sub)
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func candidateRow(_ candidate: MetadataCandidate, rank: Int) -> some View {
        Button { playCandidate(candidate) } label: {
            HStack(spacing: 12) {
                Text("\(rank)")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.sub)
                    .frame(width: 20)
                if let url = candidate.artworkURL {
                    AsyncImage(url: url) { image in
                        image.resizable().scaledToFill()
                    } placeholder: { Theme.card }
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(candidate.title).foregroundStyle(.white).lineLimit(1)
                    Text(candidate.album)
                        .font(.system(size: 13)).foregroundStyle(Theme.sub).lineLimit(1)
                }
                Spacer()
                if playingTitle == candidate.title {
                    ProgressView().tint(.white)
                } else {
                    Text(candidate.durationText)
                        .font(.system(size: 13)).foregroundStyle(Theme.sub)
                }
            }
            .fullRowHitArea(minHeight: 56)
        }
        .buttonStyle(.plain)
    }

    private func playCandidate(_ candidate: MetadataCandidate) {
        playingTitle = candidate.title
        Task {
            _ = await CandidatePlayer.play(candidate, player: player)
            playingTitle = nil
        }
    }

    private func load() async {
        async let albumsTask = MetadataService.albums(forArtist: name)
        async let popularTask = MetadataService.search(title: "", artist: name)
        albums = await albumsTask
        popular = ((try? await popularTask) ?? [])
            .filter { $0.artist.localizedCaseInsensitiveContains(name)
                || name.localizedCaseInsensitiveContains($0.artist) }
        loading = false
    }
}

// MARK: - アルバムページ
struct AlbumPageView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: PlayerManager
    let request: AlbumRequest
    @State private var candidates: [MetadataCandidate] = []
    @State private var loading = true
    @State private var playingTitle: String? = nil
    @State private var playingAll = false

    private var libraryTracks: [Track] {
        library.tracks.filter { $0.album == request.album && $0.artist == request.artist }
            .sorted { ($0.trackNumber ?? 999) < ($1.trackNumber ?? 999) }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                header
                if !libraryTracks.isEmpty {
                    Text("ライブラリの曲")
                        .font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                    ForEach(libraryTracks) { track in
                        Button { player.play(track, in: libraryTracks) } label: {
                            TrackRow(track: track, isCurrent: player.current == track)
                        }
                        .buttonStyle(.plain)
                        .contextMenu { TrackMenu(track: track) }
                    }
                }
                if loading {
                    HStack(spacing: 8) {
                        ProgressView().tint(.white)
                        Text("収録曲を読み込み中…").font(.system(size: 13))
                            .foregroundStyle(Theme.sub)
                    }
                } else if !candidates.isEmpty {
                    Text("収録曲")
                        .font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                    ForEach(Array(candidates.enumerated()),
                            id: \.element.id) { index, candidate in
                        Button { playCandidate(candidate) } label: {
                            HStack(spacing: 12) {
                                Text("\(candidate.trackNumber ?? index + 1)")
                                    .font(.system(size: 14))
                                    .foregroundStyle(Theme.sub)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(candidate.title)
                                        .foregroundStyle(.white).lineLimit(1)
                                    Text(candidate.artist)
                                        .font(.system(size: 13))
                                        .foregroundStyle(Theme.sub).lineLimit(1)
                                }
                                Spacer()
                                if playingTitle == candidate.title {
                                    ProgressView().tint(.white)
                                } else {
                                    Text(candidate.durationText)
                                        .font(.system(size: 13))
                                        .foregroundStyle(Theme.sub)
                                }
                            }
                            .fullRowHitArea(minHeight: 52)
                        }
                        .buttonStyle(.plain)
                    }
                } else if libraryTracks.isEmpty {
                    Text("収録曲が見つかりませんでした")
                        .font(.system(size: 13)).foregroundStyle(Theme.sub)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 32)
        }
        .background(ScreenBackground())
        .navigationBarTitleDisplayMode(.inline)
        .task {
            candidates = await MetadataService.albumTracks(
                artist: request.artist, album: request.album)
            loading = false
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            Group {
                if let track = libraryTracks.first {
                    JacketView(track: track, size: 220, radius: 10)
                } else if let string = request.artworkURLString,
                          let url = URL(string: string) {
                    AsyncImage(url: url) { image in
                        image.resizable().scaledToFill()
                    } placeholder: { Theme.card }
                    .frame(width: 220, height: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                } else if let url = candidates.first?.artworkURL {
                    AsyncImage(url: url) { image in
                        image.resizable().scaledToFill()
                    } placeholder: { Theme.card }
                    .frame(width: 220, height: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
            .shadow(color: .black.opacity(0.5), radius: 20, y: 10)
            .frame(maxWidth: .infinity)
            Text(request.album)
                .font(.system(size: 26, weight: .bold)).tracking(-0.3)
                .foregroundStyle(.white)
            Button {
                library.artistRequest = ArtistRequest(name: request.artist)
            } label: {
                Text(request.artist)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .expandedHitArea(horizontal: 8, vertical: 10)
            }
            .buttonStyle(.plain)
            HStack(spacing: 16) {
                Text("\(candidates.isEmpty ? libraryTracks.count : candidates.count)曲")
                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
                Spacer()
                Button {
                    Haptics.light()
                    if !libraryTracks.isEmpty {
                        player.play(libraryTracks[0], in: libraryTracks)
                    } else if !candidates.isEmpty {
                        playingAll = true
                        Task {
                            _ = await CandidatePlayer.playAll(candidates, player: player)
                            playingAll = false
                        }
                    }
                } label: {
                    ZStack {
                        Circle().fill(Theme.green).frame(width: 56, height: 56)
                        if playingAll {
                            ProgressView().tint(.black)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 22)).foregroundStyle(.black)
                        }
                    }
                    .expandedHitArea(6)
                }
                .buttonStyle(PressableStyle())
                .disabled(libraryTracks.isEmpty && candidates.isEmpty)
            }
        }
        .padding(.top, 8)
    }

    private func playCandidate(_ candidate: MetadataCandidate) {
        playingTitle = candidate.title
        Task {
            _ = await CandidatePlayer.play(candidate, player: player)
            playingTitle = nil
        }
    }
}

// MARK: - Liked Songs（お気に入り専用画面）
struct LikedSongsView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: PlayerManager
    @State private var sortNewest = true

    private var liked: [Track] {
        let base = library.favorites
        return sortNewest
            ? base.sorted { $0.addedAt > $1.addedAt }
            : base.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        List {
            header.plainRow()
            if liked.isEmpty {
                EmptyStateView(title: "お気に入りはまだありません",
                               message: "曲の＋ボタンや長押しメニューから\nお気に入りに追加できるよ")
                    .plainRow()
            } else {
                ForEach(liked) { track in
                    Button { player.play(track, in: liked) } label: {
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
                        Button(role: .destructive) {
                            Haptics.medium()
                            library.toggleLike(track)
                        } label: {
                            Label("お気に入りから外す", systemImage: "heart.slash")
                        }
                        .tint(.red)
                    }
                    .contextMenu { TrackMenu(track: track) }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(ScreenBackground())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        sortNewest = true
                    } label: {
                        Label("最近追加した順",
                              systemImage: sortNewest ? "checkmark" : "clock")
                    }
                    Button {
                        sortNewest = false
                    } label: {
                        Label("タイトル順",
                              systemImage: sortNewest ? "textformat" : "checkmark")
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 16) {
            ZStack {
                LinearGradient(colors: [Color.purple, Color.blue],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "heart.fill")
                    .font(.system(size: 72)).foregroundStyle(.white)
            }
            .frame(width: 220, height: 220)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .shadow(color: .black.opacity(0.5), radius: 20, y: 10)
            .frame(maxWidth: .infinity)
            Text("お気に入り")
                .font(.system(size: 28, weight: .bold)).tracking(-0.3)
                .foregroundStyle(.white)
            Text("\(liked.count)曲")
                .font(.system(size: 13)).foregroundStyle(Theme.sub)
            HStack(spacing: 20) {
                Button {
                    Haptics.selection()
                    player.shuffle = true
                    if let first = liked.randomElement() {
                        player.play(first, in: liked)
                    }
                } label: {
                    Image(systemName: "shuffle")
                        .font(.system(size: 22))
                        .foregroundStyle(player.shuffle ? Theme.green : .white)
                        .frame(width: 44, height: 44).expandedHitArea(8)
                }
                .disabled(liked.isEmpty)
                Spacer()
                Button {
                    Haptics.light()
                    if let first = liked.first { player.play(first, in: liked) }
                } label: {
                    ZStack {
                        Circle().fill(Theme.green).frame(width: 56, height: 56)
                        Image(systemName: "play.fill")
                            .font(.system(size: 22)).foregroundStyle(.black)
                    }
                    .expandedHitArea(8)
                }
                .disabled(liked.isEmpty)
            }
        }
        .padding(.bottom, 8)
    }
}
