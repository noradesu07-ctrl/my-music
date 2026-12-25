import SwiftUI
import UIKit

// MARK: - ホームの発見・推薦棚（フェーズ3）

/// Daily Mix / Discover Weekly / Release Radar / daylist / On Repeat /
/// AI DJ / 統計への入口。履歴が無い間は出さない（初回空ライブラリ維持）。
struct DiscoveryShelfView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: PlayerManager
    @State private var discoverMix: GeneratedMix? = nil
    @State private var enrichedMixes: [String: GeneratedMix] = [:]
    @State private var radarAlbums: [AlbumInfo] = []
    @State private var loadedKey = ""

    private var dailyMixes: [GeneratedMix] {
        RecommendationService.dailyMixes(tracks: library.tracks, history: library.history)
    }
    private var daylist: GeneratedMix? {
        RecommendationService.daylist(tracks: library.tracks, history: library.history)
    }
    private var onRepeat: GeneratedMix? {
        RecommendationService.onRepeat(tracks: library.tracks, history: library.history)
    }
    private var localDiscover: GeneratedMix? {
        RecommendationService.discoverWeeklyLocal(tracks: library.tracks,
                                                  history: library.history)
    }

    var body: some View {
        if library.history.isEmpty {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 11) {
                Text("あなたへのおすすめ")
                    .font(.system(size: 20, weight: .bold)).tracking(-0.3)
                    .foregroundStyle(.white)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 14) {
                        ForEach(dailyMixes) { mix in mixCard(enrichedMixes[mix.id] ?? mix) }
                        if let mix = discoverMix ?? localDiscover {
                            mixCard(enrichedMixes[mix.id] ?? mix)
                        }
                        if !radarAlbums.isEmpty { radarCard }
                        if let mix = daylist { mixCard(enrichedMixes[mix.id] ?? mix) }
                        if let mix = onRepeat { mixCard(mix) }
                        djCard
                        statsCard
                    }
                    .padding(.vertical, 2)
                }
                .scrollClipDisabled()
            }
            .task(id: library.history.count) { await loadRemote() }
        }
    }

    /// Discover WeeklyへYTM関連曲を足し、Release Radarの新着アルバムを取る。
    /// オフライン/データセーバー時はローカル生成だけで成立させる。
    private func loadRemote() async {
        let key = "\(library.history.count)-\(library.followedArtists.count)"
        guard key != loadedKey else { return }
        loadedKey = key
        guard AppSettings.canFetchRecommendations else { return }

        // Daily Mix / Discover Weekly / daylistにライブラリ外の曲を混ぜる
        // （既知3割・新規7割）。On Repeatは定義上ライブラリ曲のみ。
        let targets = dailyMixes + [localDiscover, daylist].compactMap { $0 }
        await withTaskGroup(of: GeneratedMix?.self) { group in
            for mix in targets where enrichedMixes[mix.id] == nil {
                let libraryTracks = library.tracks
                group.addTask {
                    await RecommendationService.enrich(mix, libraryTracks: libraryTracks)
                }
            }
            for await enriched in group {
                if let enriched { enrichedMixes[enriched.id] = enriched }
            }
        }
        if let discover = localDiscover, let enriched = enrichedMixes[discover.id] {
            discoverMix = enriched
        }

        var artistNames = library.followedArtists.map(\.name)
        for pair in RecommendationService.artistWeights(history: library.history).prefix(3)
        where !artistNames.contains(pair.artist) {
            artistNames.append(pair.artist)
        }
        var albums: [AlbumInfo] = []
        let cutoff = Date().addingTimeInterval(-365 * 24 * 3600)
        for name in artistNames.prefix(6) {
            let found = await MetadataService.albums(forArtist: name)
            if let newest = found.first,
               let date = newest.releaseDate, date >= cutoff {
                albums.append(newest)
            }
        }
        radarAlbums = albums.sorted {
            ($0.releaseDate ?? .distantPast) > ($1.releaseDate ?? .distantPast)
        }
    }

    private func mixCard(_ mix: GeneratedMix) -> some View {
        NavigationLink {
            GeneratedMixDetailView(mix: mix)
        } label: {
            cardBody(title: mix.title, reason: mix.reason,
                     icon: mix.iconName, hue: mix.hue)
        }
        .buttonStyle(PressableStyle())
    }

    private var radarCard: some View {
        NavigationLink {
            ReleaseRadarView(albums: radarAlbums)
        } label: {
            cardBody(title: "Release Radar",
                     reason: "フォロー中・よく聴くアーティストの新着",
                     icon: "antenna.radiowaves.left.and.right", hue: 0.62)
        }
        .buttonStyle(PressableStyle())
    }

    private var djCard: some View {
        Button {
            Haptics.selection()
            startDJ()
        } label: {
            cardBody(title: "AI DJ",
                     reason: AppSettings.aiDJ
                        ? "声で案内しながらおすすめを流すよ"
                        : "おすすめを続けて流すよ（声の案内は設定でON）",
                     icon: "waveform", hue: 0.85)
        }
        .buttonStyle(PressableStyle())
    }

    private var statsCard: some View {
        NavigationLink {
            ListeningStatsView()
        } label: {
            cardBody(title: "聴取統計",
                     reason: "直近30日とWrappedまとめ",
                     icon: "chart.bar.fill", hue: 0.45)
        }
        .buttonStyle(PressableStyle())
    }

    private func cardBody(title: String, reason: String, icon: String,
                          hue: Double) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .bottomLeading) {
                LinearGradient(
                    colors: [Color(hue: hue, saturation: 0.65, brightness: 0.75),
                             Color(hue: hue + 0.06, saturation: 0.7, brightness: 0.35)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: icon)
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(12)
            }
            .frame(width: 148, height: 148)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white).lineLimit(1)
            Text(reason)
                .font(.system(size: 12))
                .foregroundStyle(Theme.sub).lineLimit(2)
                .multilineTextAlignment(.leading)
        }
        .frame(width: 148, height: 196, alignment: .topLeading)
        .expandedHitArea(6)
    }

    private func startDJ() {
        var seen = Set<UUID>()
        var tracks: [Track] = []
        var reasons: [UUID: String] = [:]
        let mixes = [onRepeat, dailyMixes.first, discoverMix ?? localDiscover, daylist]
            .compactMap { $0 }
        for mix in mixes {
            for track in mix.tracks where seen.insert(track.id).inserted {
                tracks.append(track)
                reasons[track.id] = mix.reason
            }
        }
        if tracks.isEmpty { tracks = library.tracks }
        player.startAIDJ(tracks: Array(tracks.prefix(30)), reasons: reasons)
    }
}

// MARK: - 生成プレイリスト詳細

struct GeneratedMixDetailView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: PlayerManager
    let mix: GeneratedMix
    @State private var enrichedMix: GeneratedMix? = nil
    @State private var enriching = false
    @State private var enrichFailed = false

    private var displayMix: GeneratedMix { enrichedMix ?? mix }

    var body: some View {
        List {
            header.plainRow()
            ForEach(displayMix.tracks) { track in
                Button { player.play(track, in: displayMix.tracks) } label: {
                    HStack(spacing: 12) {
                        JacketView(track: track, size: 44, radius: 5)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.title)
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(player.current?.id == track.id
                                                 ? Theme.green : .white)
                                .lineLimit(1)
                            Text(track.isStreaming
                                 ? "\(track.artist) ・ おすすめ"
                                 : track.artist)
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.sub).lineLimit(1)
                        }
                        Spacer()
                        Text(track.durationText)
                            .font(.system(size: 13)).foregroundStyle(Theme.sub)
                    }
                    .fullRowHitArea(minHeight: 58)
                }
                .buttonStyle(.plain)
                .plainRow()
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    Button {
                        Haptics.selection()
                        player.playNext(track)
                    } label: {
                        Label("次に再生",
                              systemImage: "text.line.first.and.arrowtriangle.forward")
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
                .contextMenu { TrackMenu(track: track) }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(ScreenBackground())
        .navigationBarTitleDisplayMode(.inline)
        .task { await enrichIfNeeded() }
    }

    private var mixDescription: String {
        if displayMix.enriched { return "よく聴く曲＋似た新しい曲" }
        if enriching { return "似た新しい曲を探しているよ" }
        if enrichFailed { return "ライブラリの曲から（新しい曲を取得できなかった）" }
        return "履歴から自動生成"
    }

    /// 棚で未取得だった場合、詳細を開いた時点でライブラリ外の曲を混ぜる。
    /// On Repeat（seedTracksなし・繰り返し聴いた曲）は対象外。
    private func enrichIfNeeded() async {
        guard !mix.enriched, enrichedMix == nil, !mix.seedTracks.isEmpty,
              AppSettings.canFetchRecommendations else {
            if !mix.enriched, !mix.seedTracks.isEmpty { enrichFailed = true }
            return
        }
        enriching = true
        defer { enriching = false }
        if let enriched = await RecommendationService.enrich(
            mix, libraryTracks: library.tracks) {
            enrichedMix = enriched
        } else {
            enrichFailed = true
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            ZStack(alignment: .bottomLeading) {
                LinearGradient(
                    colors: [Color(hue: displayMix.hue, saturation: 0.65, brightness: 0.75),
                             Color(hue: displayMix.hue + 0.06, saturation: 0.7, brightness: 0.35)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: displayMix.iconName)
                    .font(.system(size: 44, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(18)
            }
            .frame(width: 220, height: 220)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .shadow(color: .black.opacity(0.5), radius: 20, y: 10)
            .frame(maxWidth: .infinity)

            Text(displayMix.title)
                .font(.system(size: 28, weight: .bold)).tracking(-0.3)
                .foregroundStyle(.white)
            Text(displayMix.reason)
                .font(.system(size: 13)).foregroundStyle(Theme.sub)
            Text("\(displayMix.tracks.count)曲 ・ \(mixDescription)")
                .font(.system(size: 13)).foregroundStyle(Theme.sub)
            HStack(spacing: 20) {
                Button {
                    Haptics.selection()
                    player.shuffle = true
                    if let first = displayMix.tracks.randomElement() {
                        player.play(first, in: displayMix.tracks)
                    }
                } label: {
                    Image(systemName: "shuffle")
                        .font(.system(size: 22))
                        .foregroundStyle(player.shuffle ? Theme.green : .white)
                        .frame(width: 44, height: 44).expandedHitArea(8)
                }
                .disabled(displayMix.tracks.isEmpty)
                Spacer()
                Button {
                    Haptics.light()
                    if let first = displayMix.tracks.first {
                        player.play(first, in: displayMix.tracks)
                    }
                } label: {
                    ZStack {
                        Circle().fill(Theme.green).frame(width: 56, height: 56)
                        Image(systemName: "play.fill")
                            .font(.system(size: 22)).foregroundStyle(.black)
                    }
                    .expandedHitArea(8)
                }
                .disabled(displayMix.tracks.isEmpty)
            }
        }
        .padding(.bottom, 8)
    }
}

// MARK: - Release Radar

struct ReleaseRadarView: View {
    @EnvironmentObject var library: LibraryStore
    let albums: [AlbumInfo]

    var body: some View {
        List {
            VStack(alignment: .leading, spacing: 8) {
                Text("Release Radar")
                    .font(.system(size: 28, weight: .bold)).tracking(-0.3)
                    .foregroundStyle(.white)
                Text("フォロー中・よく聴くアーティストの直近1年の新着アルバム")
                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
            }
            .plainRow()
            ForEach(albums) { album in
                Button {
                    library.albumRequest = AlbumRequest(
                        artist: album.artist, album: album.name,
                        artworkURLString: album.artworkURL?.absoluteString)
                } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            LinearGradient(
                                colors: [Theme.green.opacity(0.8),
                                         Theme.green.opacity(0.35)],
                                startPoint: .topLeading, endPoint: .bottomTrailing)
                            Image(systemName: "sparkles")
                                .foregroundStyle(.black.opacity(0.7))
                        }
                        .frame(width: 52, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(album.name)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white).lineLimit(1)
                            Text(album.artist)
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.sub).lineLimit(1)
                        }
                        Spacer()
                        if let date = album.releaseDate {
                            Text(date.formatted(date: .abbreviated, time: .omitted))
                                .font(.system(size: 12)).foregroundStyle(Theme.sub)
                        }
                    }
                    .fullRowHitArea(minHeight: 64)
                }
                .buttonStyle(.plain)
                .plainRow()
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(ScreenBackground())
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 聴取統計 / Wrapped

struct ListeningStatsView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: PlayerManager
    @State private var shareItem: ShareImageItem? = nil

    private var stats: ListeningStats {
        RecommendationService.stats(tracks: library.tracks, history: library.history)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if stats.isEmpty {
                    EmptyStateView(title: "まだ統計がありません",
                                   message: "曲を聴くと、ここに聴取統計と\nWrappedまとめが出るよ")
                } else {
                    summaryCard
                    topTracksCard(title: "直近4週間のトップ曲",
                                  items: stats.topTracks4w)
                    topArtistsCard(title: "直近4週間のトップアーティスト",
                                   items: stats.topArtists4w)
                    wrappedCard
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(ScreenBackground())
        .navigationTitle("聴取統計")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.image])
        }
    }

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("直近30日")
                .font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
            HStack(spacing: 12) {
                statBlock(value: RecommendationService.durationText(stats.totalSeconds30d),
                          label: "聴いた時間")
                statBlock(value: "\(stats.playCount30d)回", label: "再生")
                statBlock(value: "\(stats.uniqueArtists30d)組", label: "アーティスト")
                statBlock(value: "\(stats.activeDays30d)日", label: "聴いた日")
            }
        }
        .padding(16)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private func statBlock(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 16, weight: .bold)).foregroundStyle(Theme.green)
                .lineLimit(1).minimumScaleFactor(0.7)
            Text(label)
                .font(.system(size: 11)).foregroundStyle(Theme.sub)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func topTracksCard(
        title: String,
        items: [(track: Track, count: Int, seconds: Double)]
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
            if items.isEmpty {
                Text("まだデータが少ないよ")
                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
            }
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                Button {
                    player.play(item.track, in: items.map(\.track))
                } label: {
                    HStack(spacing: 12) {
                        Text("\(index + 1)")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(Theme.sub)
                            .frame(width: 24)
                        JacketView(track: item.track, size: 44, radius: 5)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.track.title)
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(.white).lineLimit(1)
                            Text(item.track.artist)
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.sub).lineLimit(1)
                        }
                        Spacer()
                        Text("\(item.count)回")
                            .font(.system(size: 13)).foregroundStyle(Theme.sub)
                    }
                    .fullRowHitArea(minHeight: 56)
                }
                .buttonStyle(PressableStyle())
            }
        }
        .padding(16)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private func topArtistsCard(
        title: String,
        items: [(artist: String, count: Int, seconds: Double)]
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
            if items.isEmpty {
                Text("まだデータが少ないよ")
                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
            }
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                Button {
                    library.artistRequest = ArtistRequest(name: item.artist)
                } label: {
                    HStack(spacing: 12) {
                        Text("\(index + 1)")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(Theme.sub)
                            .frame(width: 24)
                        ZStack {
                            Circle().fill(Color.white.opacity(0.08))
                            Image(systemName: "person.fill")
                                .foregroundStyle(Theme.sub)
                        }
                        .frame(width: 44, height: 44)
                        Text(item.artist)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.white).lineLimit(1)
                        Spacer()
                        Text("\(item.count)回 ・ \(RecommendationService.durationText(item.seconds))")
                            .font(.system(size: 13)).foregroundStyle(Theme.sub)
                    }
                    .fullRowHitArea(minHeight: 56)
                }
                .buttonStyle(PressableStyle())
            }
        }
        .padding(16)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var wrappedCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(stats.year)年 Wrapped")
                .font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
            Text("今年は\(RecommendationService.durationText(stats.totalSecondsYear))、\(stats.playCountYear)回聴いたよ")
                .font(.system(size: 14)).foregroundStyle(Theme.sub)
            if let top = stats.topTracksYear.first {
                Text("一番聴いた曲：「\(top.track.title)」\(top.track.artist)（\(top.count)回）")
                    .font(.system(size: 14)).foregroundStyle(.white)
            }
            if let top = stats.topArtistsYear.first {
                Text("一番聴いたアーティスト：\(top.artist)（\(top.count)回）")
                    .font(.system(size: 14)).foregroundStyle(.white)
            }
            Button {
                shareWrapped()
            } label: {
                Label("Wrappedカードを共有", systemImage: "square.and.arrow.up")
                    .font(.system(size: 15, weight: .bold))
                    .frame(maxWidth: .infinity).frame(height: 44)
                    .background(Theme.green).foregroundStyle(.black)
                    .clipShape(Capsule())
            }
        }
        .padding(16)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private func shareWrapped() {
        let card = WrappedShareCard(stats: stats)
        let renderer = ImageRenderer(content: card)
        renderer.scale = 3
        if let image = renderer.uiImage {
            shareItem = ShareImageItem(image: image)
        }
    }
}

/// Wrapped共有カード（画像生成用）
struct WrappedShareCard: View {
    let stats: ListeningStats

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.05, green: 0.35, blue: 0.18), .black],
                startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(alignment: .leading, spacing: 18) {
                Text("\(stats.year) Wrapped")
                    .font(.system(size: 34, weight: .heavy)).foregroundStyle(.white)
                Text("聴いた時間 \(RecommendationService.durationText(stats.totalSecondsYear)) ・ \(stats.playCountYear)回")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Theme.green)
                if !stats.topTracksYear.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("トップ曲")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white.opacity(0.6))
                        ForEach(Array(stats.topTracksYear.prefix(5).enumerated()),
                                id: \.offset) { index, item in
                            Text("\(index + 1). \(item.track.title) — \(item.track.artist)")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white).lineLimit(1)
                        }
                    }
                }
                if !stats.topArtistsYear.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("トップアーティスト")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white.opacity(0.6))
                        ForEach(Array(stats.topArtistsYear.prefix(3).enumerated()),
                                id: \.offset) { index, item in
                            Text("\(index + 1). \(item.artist)")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white).lineLimit(1)
                        }
                    }
                }
                Spacer()
                Text("MyMusic")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white.opacity(0.5))
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(width: 360, height: 450)
    }
}

// MARK: - Enhance（プレイリスト下部のおすすめ追加）

struct PlaylistEnhanceSection: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: PlayerManager
    let playlist: Playlist
    @Binding var enhanceEnabled: Bool
    @Binding var suggestions: [Track]
    @State private var loading = false
    @State private var loaded = false
    @State private var addedIDs: Set<UUID> = []
    /// 既に出したおすすめ（更新で別曲を出すため除外する）
    @State private var seenKeys: Set<String> = []
    @State private var refreshCount = 0

    var body: some View {
        Group {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("おすすめを追加")
                        .font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                    Text(enhanceEnabled
                         ? "再生するとキューの続きにも入るよ"
                         : "このプレイリストに合いそうな曲")
                        .font(.system(size: 12)).foregroundStyle(Theme.sub)
                }
                Spacer()
                if enhanceEnabled {
                    Button {
                        Haptics.selection()
                        Task { await load(refresh: true) }
                    } label: {
                        if loading {
                            ProgressView().tint(.white)
                                .frame(width: 44, height: 44)
                        } else {
                            Label("更新", systemImage: "arrow.clockwise")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Theme.green)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(loading)
                    .accessibilityLabel("おすすめを更新")
                }
                Toggle("", isOn: $enhanceEnabled)
                    .labelsHidden()
                    .tint(Theme.green)
            }
            .plainRow()
            if enhanceEnabled {
                if loading {
                    HStack(spacing: 10) {
                        ProgressView().tint(.white)
                        Text("おすすめを探しているよ")
                            .font(.system(size: 13)).foregroundStyle(Theme.sub)
                    }
                    .plainRow()
                } else if suggestions.isEmpty && loaded {
                    Text("おすすめが見つからなかったよ")
                        .font(.system(size: 13)).foregroundStyle(Theme.sub)
                        .plainRow()
                }
                ForEach(suggestions) { track in
                    suggestionRow(track)
                        .plainRow()
                }
            }
        }
        .task(id: playlist.id) {
            if enhanceEnabled { await load() }
        }
        .onChange(of: enhanceEnabled) { _, enabled in
            if enabled {
                if !loaded {
                    Task { await load() }
                } else {
                    appendSuggestionsToQueueIfPlayingPlaylist()
                }
            } else {
                // OFFにしたら、キュー末尾のおすすめ曲も外す
                player.removeFromUpcoming(suggestions)
            }
        }
    }

    private func suggestionRow(_ track: Track) -> some View {
        let inPlaylist = library.tracks(in: playlist).contains {
            $0.id == track.id
                || ($0.streamVideoID != nil && $0.streamVideoID == track.streamVideoID)
        }
        let added = addedIDs.contains(track.id) || inPlaylist
        return HStack(spacing: 12) {
            Button {
                let queueTracks = library.tracks(in: playlist) + suggestions
                player.play(track, in: queueTracks)
            } label: {
                HStack(spacing: 12) {
                    JacketView(track: track, size: 44, radius: 5)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.white).lineLimit(1)
                        Text(track.isStreaming
                             ? "\(track.artist) ・ おすすめ"
                             : track.artist)
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.sub).lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            Spacer()
            Button {
                guard !added else { return }
                Haptics.success()
                // 未ダウンロード曲はストリーミング曲としてライブラリへ入れてから
                // プレイリストに追加する（ユーザーの明示操作のみ）
                let existing = library.tracks.first {
                    $0.id == track.id
                        || ($0.streamVideoID != nil
                            && $0.streamVideoID == track.streamVideoID)
                }
                let target: Track
                if let existing {
                    target = existing
                } else {
                    library.add(track)
                    target = track
                }
                library.addToPlaylist(target, playlist: playlist)
                addedIDs.insert(track.id)
            } label: {
                Image(systemName: added ? "checkmark.circle.fill" : "plus.circle")
                    .font(.system(size: 26))
                    .foregroundStyle(Theme.green)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(added)
            .accessibilityLabel(added ? "追加済み" : "プレイリストに追加")
        }
        .fullRowHitArea(minHeight: 58)
    }

    private func load(refresh: Bool = false) async {
        guard !loading else { return }
        loading = true
        defer { loading = false; loaded = true }
        if refresh { refreshCount += 1 }
        let current = library.tracks(in: playlist)
        let playlistKeys = Set(current.map(RecommendationService.trackKey))
        // 更新時は既出を除外して別曲を出す。種曲も回して変える。
        let exclude = playlistKeys.union(refresh ? seenKeys : [])
        var result: [Track] = []
        if AppSettings.canFetchRecommendations, !current.isEmpty {
            let seedStart = refreshCount * 2 % current.count
            let seeds = (0..<min(2, current.count)).map {
                current[(seedStart + $0) % current.count]
            }
            var seen = Set<String>()
            for seed in seeds {
                for track in await YouTubeMusicService.radioTracks(for: seed) {
                    let key = RecommendationService.trackKey(track)
                    guard !exclude.contains(key), seen.insert(key).inserted
                    else { continue }
                    result.append(track)
                }
                if result.count >= 12 { break }
            }
        }
        if result.count < 10 {
            let local = RecommendationService.enhanceLocal(
                playlistTracks: current, tracks: library.tracks,
                history: library.history)
                .filter { !exclude.contains(RecommendationService.trackKey($0)) }
                .shuffled()
            for track in local where result.count < 10 {
                if !result.contains(where: { $0.id == track.id }) {
                    result.append(track)
                }
            }
        }
        // 既出除外で空になったら、除外なしで取り直して空表示にしない
        if result.isEmpty, refresh {
            seenKeys = []
            loading = false
            await load()
            return
        }
        result = Array(result.prefix(12))
        // ジャケットURLが無いおすすめはiTunes JP候補で補完する
        suggestions = await withTaskGroup(of: (Int, Track).self) { group in
            for (index, track) in result.enumerated() {
                group.addTask {
                    var track = track
                    if track.artworkFileName == nil,
                       (track.artworkURLString ?? "").isEmpty,
                       let candidates = try? await MetadataService.search(
                           title: track.title, artist: track.artist),
                       let best = MetadataService.best(
                           from: candidates, title: track.title,
                           artist: track.artist, duration: track.duration),
                       let art = best.artworkURL {
                        track.artworkURLString = art.absoluteString
                        if track.album.isEmpty { track.album = best.album }
                    }
                    return (index, track)
                }
            }
            var enriched = result
            for await (index, track) in group { enriched[index] = track }
            return enriched
        }
        seenKeys.formUnion(suggestions.map(RecommendationService.trackKey))
        if enhanceEnabled { appendSuggestionsToQueueIfPlayingPlaylist() }
    }

    /// このプレイリストを再生中なら、おすすめをキューの続きに足す。
    private func appendSuggestionsToQueueIfPlayingPlaylist() {
        guard let current = player.current,
              library.tracks(in: playlist).contains(where: { $0.id == current.id })
        else { return }
        let added = player.appendToQueueEnd(suggestions)
        if added > 0 {
            player.showQueueMessage("おすすめを\(added)曲、キューの続きに入れたよ")
        }
    }
}

// MARK: - フェーズ3設定カード（設定画面に差し込む）

struct Phase3SettingsCards: View {
    @EnvironmentObject var player: PlayerManager
    @AppStorage("smartShuffleEnabled") private var smartShuffle = false
    @AppStorage("enhanceEnabled") private var enhance = true
    @AppStorage("fewerRepeatsEnabled") private var fewerRepeats = true
    @AppStorage("aiDJEnabled") private var aiDJ = false
    @AppStorage("canvasEnabled") private var canvas = true
    @AppStorage("lyricsTranslationEnabled") private var lyricsTranslation = false
    @AppStorage("dataSaverEnabled") private var dataSaver = false
    @AppStorage("offlineModeEnabled") private var offlineMode = false
    @AppStorage("qualityWifi") private var qualityWifi = 2
    @AppStorage("qualityCellular") private var qualityCellular = 1
    @AppStorage("qualityDownload") private var qualityDownload = 2
    @AppStorage("eqEnabled") private var eqEnabled = false

    var body: some View {
        discoveryCard
        eqCard
        dataCard
    }

    private func card<Content: View>(title: String,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private func settingToggle(_ label: String, isOn: Binding<Bool>) -> some View {
        Toggle(label, isOn: isOn)
            .font(.system(size: 14)).foregroundStyle(.white)
            .tint(Theme.green).frame(minHeight: 44)
    }

    private var discoveryCard: some View {
        card(title: "発見・推薦") {
            settingToggle("Smart Shuffle（似た曲をシャッフルに混ぜる）", isOn: $smartShuffle)
            settingToggle("Enhance（プレイリストにおすすめを表示）", isOn: $enhance)
            settingToggle("Fewer repeats（直近の曲を避けてシャッフル）", isOn: $fewerRepeats)
            settingToggle("AI DJ（曲間に声で案内する）", isOn: $aiDJ)
            settingToggle("Canvas（ジャケットアニメーション）", isOn: $canvas)
            settingToggle("歌詞翻訳を表示", isOn: $lyricsTranslation)
            Text("Daily MixやDiscover Weeklyはホームのおすすめ棚に出るよ。履歴が無い間は表示されない。")
                .font(.system(size: 12)).foregroundStyle(Theme.sub)
        }
    }

    private var eqCard: some View {
        card(title: "イコライザ") {
            settingToggle("EQを使う", isOn: $eqEnabled)
                .onChange(of: eqEnabled) { _, _ in player.refreshVolumeGain() }
            NavigationLink {
                EQSettingsView()
            } label: {
                HStack {
                    Text("プリセットと5バンド調整")
                        .font(.system(size: 14)).foregroundStyle(.white)
                    Spacer()
                    Text(EQSettings.presetName)
                        .font(.system(size: 13)).foregroundStyle(Theme.sub)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.sub)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var dataCard: some View {
        card(title: "データ・音質") {
            settingToggle("データセーバー（低音質・先読みなし）", isOn: $dataSaver)
            settingToggle("オフラインモード（ストリーミング停止）", isOn: $offlineMode)
            qualityPicker(label: "Wi-Fi再生の音質", selection: $qualityWifi)
            qualityPicker(label: "モバイル回線の音質", selection: $qualityCellular)
            qualityPicker(label: "ダウンロードの音質", selection: $qualityDownload)
            Text("節約は最も低いAAC、標準/高音質は最も高いAACだよ。")
                .font(.system(size: 12)).foregroundStyle(Theme.sub)
        }
    }

    private func qualityPicker(label: String, selection: Binding<Int>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 14)).foregroundStyle(.white)
            Picker(label, selection: selection) {
                Text("節約").tag(0)
                Text("標準").tag(1)
                Text("高音質").tag(2)
            }
            .pickerStyle(.segmented)
        }
    }
}

// MARK: - EQ設定画面

struct EQSettingsView: View {
    @EnvironmentObject var player: PlayerManager
    @AppStorage("eqEnabled") private var eqEnabled = false
    @State private var gains: [Double] = EQSettings.gainsDB
    @State private var presetName: String = EQSettings.presetName

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Toggle("EQを使う", isOn: $eqEnabled)
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                    .tint(Theme.green).frame(minHeight: 44)
                    .onChange(of: eqEnabled) { _, _ in player.refreshVolumeGain() }

                Text("プリセット")
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()),
                                    GridItem(.flexible())], spacing: 8) {
                    ForEach(EQSettings.presets) { preset in
                        Button {
                            Haptics.selection()
                            gains = preset.gains
                            presetName = preset.name
                            save()
                        } label: {
                            Text(preset.name)
                                .font(.system(size: 13, weight: .semibold))
                                .frame(maxWidth: .infinity).frame(height: 44)
                                .background(presetName == preset.name
                                            ? Theme.green : Color.white.opacity(0.10))
                                .foregroundStyle(presetName == preset.name
                                                 ? .black : .white)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(PressableStyle())
                    }
                }

                Text("5バンド調整")
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                ForEach(0..<5, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(EQSettings.bandLabels[index])
                                .font(.system(size: 13)).foregroundStyle(Theme.sub)
                            Spacer()
                            Text(String(format: "%+.0fdB", gains[index]))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        Slider(value: bandBinding(index), in: -12...12, step: 1)
                            .tint(Theme.green)
                    }
                }
                Text("音量統一と一緒に働くよ。EQをOFFにすると素の音に戻る。上げすぎた分はリミッターで音割れを防ぐ。")
                    .font(.system(size: 12)).foregroundStyle(Theme.sub)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(ScreenBackground())
        .navigationTitle("イコライザ")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func bandBinding(_ index: Int) -> Binding<Double> {
        Binding(
            get: { gains[index] },
            set: { value in
                gains[index] = value
                presetName = "カスタム"
                save()
            })
    }

    private func save() {
        EQSettings.gainsDB = gains
        EQSettings.presetName = presetName
        player.refreshVolumeGain()
    }
}
