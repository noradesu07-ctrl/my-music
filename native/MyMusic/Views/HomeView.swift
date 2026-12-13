import SwiftUI

struct HomeView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: PlayerManager
    @State private var chip = "すべて"

    private var greeting: String {
        let h = Calendar.current.component(.hour, from: Date())
        switch h {
        case 5..<11: return "おはよう"
        case 11..<17: return "こんにちは"
        default: return "こんばんは"
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(greeting)
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.white)
                    chips
                    shortcuts
                    if !library.recentlyPlayed.isEmpty {
                        shelf(title: "最近聴いた曲", tracks: library.recentlyPlayed)
                    }
                    if !library.favorites.isEmpty {
                        shelf(title: "お気に入り", tracks: library.favorites)
                    }
                    shelf(title: "最近追加した曲", tracks: library.recentlyAdded)
                    shelf(title: "あなたへのおすすめ", tracks: Array(library.tracks.shuffled()))
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .background(Theme.bg)
            .navigationBarHidden(true)
        }
    }

    private var chips: some View {
        HStack(spacing: 8) {
            ForEach(["すべて", "音楽", "お気に入り"], id: \.self) { name in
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
            Spacer()
        }
    }

    private var shortcuts: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                  spacing: 8) {
            ForEach(Array(library.tracks.prefix(6))) { track in
                Button { player.play(track, in: library.tracks) } label: {
                    HStack(spacing: 0) {
                        JacketView(track: track, size: 56, radius: 4)
                        Text(track.title)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, 8)
                        Spacer(minLength: 0)
                    }
                    .frame(height: 56)
                    .background(Color.white.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
            }
        }
    }

    private func shelf(title: String, tracks: [Track]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.white)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 16) {
                    ForEach(tracks) { track in
                        Button { player.play(track, in: library.tracks) } label: {
                            ShelfCard(track: track)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}
