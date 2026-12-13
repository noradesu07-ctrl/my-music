import SwiftUI
import UniformTypeIdentifiers

struct SearchView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: PlayerManager
    @State private var query = ""

    private var results: [Track] {
        guard !query.isEmpty else { return [] }
        return library.tracks.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
            $0.artist.localizedCaseInsensitiveContains(query)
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
                        TextField("曲・アーティストを検索", text: $query)
                            .foregroundStyle(.black)
                            .autocorrectionDisabled()
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 48)
                    .background(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    if query.isEmpty {
                        categoryTiles
                    } else {
                        ForEach(results) { track in
                            Button { player.play(track, in: library.tracks) } label: {
                                TrackRow(track: track, isCurrent: player.current == track)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
            .background(Theme.bg)
            .navigationBarHidden(true)
        }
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

struct LibraryView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: PlayerManager

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("ライブラリ")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.bottom, 8)
                    ForEach(library.tracks) { track in
                        Button { player.play(track, in: library.tracks) } label: {
                            TrackRow(track: track, isCurrent: player.current == track)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
            .background(Theme.bg)
            .navigationBarHidden(true)
        }
    }
}

struct ImportView: View {
    @EnvironmentObject var library: LibraryStore
    @State private var showPicker = false
    @State private var youtubeURL = ""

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
                                Text("MP3 / M4A / WAV / LRC").font(.system(size: 13)).foregroundStyle(Theme.sub)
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
                            .padding(.horizontal, 12)
                            .frame(height: 48)
                            .background(Color.white.opacity(0.1))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .foregroundStyle(.white)
                        Text("抽出・候補検索・歌詞取得・タイミング修正まで自動（次バージョンで実装）")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.sub)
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
        }
    }
}
