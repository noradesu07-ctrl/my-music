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
                LazyVStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle().fill(Theme.green).frame(width: 32, height: 32)
                            Image(systemName: "music.note")
                                .font(.system(size: 14, weight: .bold)).foregroundStyle(.black)
                        }
                        Text(greeting)
                            .font(.system(size: 22, weight: .bold)).tracking(-0.3)
                            .foregroundStyle(.white)
                        Spacer()
                        NavigationLink { SettingsView() } label: {
                            Image(systemName: "gearshape")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                    }
                    chips
                    if library.tracks.isEmpty {
                        EmptyStateView()
                    } else if chip == "お気に入り" {
                        if library.favorites.isEmpty {
                            EmptyStateView(title: "お気に入りはまだありません",
                                           message: "曲の＋ボタンや長押しメニューから\nお気に入りに追加できるよ")
                        } else {
                            shortcuts(tracks: library.favorites)
                            shelf(title: "お気に入り", tracks: library.favorites)
                        }
                    } else if chip == "音楽" {
                        shortcuts(tracks: library.tracks)
                        shelf(title: "最近追加した曲", tracks: library.recentlyAdded)
                        shelf(title: "よく聴く曲", tracks: library.tracks.sorted { $0.playCount > $1.playCount })
                    } else {
                        shortcuts(tracks: library.tracks)
                        if !library.recentlyPlayed.isEmpty {
                            shelf(title: "最近聴いた曲", tracks: library.recentlyPlayed)
                        }
                        if !library.favorites.isEmpty {
                            shelf(title: "お気に入り", tracks: library.favorites)
                        }
                        shelf(title: "最近追加した曲", tracks: library.recentlyAdded)
                        shelf(title: "よく聴く曲", tracks: library.tracks.sorted { $0.playCount > $1.playCount })
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(ScreenBackground())
            .navigationBarHidden(true)
        }
    }

    private var chips: some View {
        HStack(spacing: 8) {
            ForEach(["すべて", "音楽", "お気に入り"], id: \.self) { name in
                ChipView(name: name, selected: chip == name) { chip = name }
            }
            Spacer()
        }
    }

    private func shortcuts(tracks: [Track]) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                  spacing: 8) {
            ForEach(Array(tracks.prefix(6))) { track in
                Button { player.play(track, in: tracks) } label: {
                    HStack(spacing: 0) {
                        JacketView(track: track, size: 48, radius: 4)
                        Text(track.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, 8)
                        Spacer(minLength: 0)
                    }
                    .frame(height: 48)
                    .background(Color(red: 0.16, green: 0.16, blue: 0.16))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressableStyle())
            }
        }
    }

    private func shelf(title: String, tracks: [Track]) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(title)
                .font(.system(size: 20, weight: .bold)).tracking(-0.3)
                .foregroundStyle(.white)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(Array(tracks.prefix(12))) { track in
                        Button { player.play(track, in: library.tracks) } label: {
                            ShelfCard(track: track)
                        }
                        .buttonStyle(PressableStyle())
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollClipDisabled()
        }
    }
}
