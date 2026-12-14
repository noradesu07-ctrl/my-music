import SwiftUI

enum Theme {
    static let bg = Color(red: 0.07, green: 0.07, blue: 0.07)       // #121212
    static let card = Color(red: 0.094, green: 0.094, blue: 0.094)  // #181818
    static let sub = Color(red: 0.65, green: 0.65, blue: 0.65)      // #a7a7a7
    static let green = Color(red: 0.12, green: 0.84, blue: 0.38)    // #1ed760
    static let elevated = Color.white.opacity(0.06)
    static let hairline = Color.white.opacity(0.08)
}

/// 画面背景：上部だけほんのり明るい縦グラデーション
struct ScreenBackground: View {
    var body: some View {
        LinearGradient(colors: [Color(red: 0.11, green: 0.11, blue: 0.12), Theme.bg, .black],
                       startPoint: .top, endPoint: .bottom)
            .ignoresSafeArea()
    }
}

extension View {
    /// 当たり判定をこのビューの矩形全体にする。
    /// 以前の「padding→contentShape→負padding」方式はScrollView/Button内で
    /// 判定が文字部分だけに縮むことがあったため、素直に全面contentShapeにする。
    func expandedHitArea(_ inset: CGFloat = 8) -> some View {
        contentShape(Rectangle())
    }
    func expandedHitArea(horizontal: CGFloat, vertical: CGFloat) -> some View {
        contentShape(Rectangle())
    }
    /// 行全体（横幅いっぱい・最低高さ）をタップ可能にする
    func fullRowHitArea(minHeight: CGFloat = 58) -> some View {
        frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
            .contentShape(Rectangle())
    }
}

/// 押下でわずかに沈むボタン
struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// フィルタチップ（選択時：白地に黒文字）
struct ChipView: View {
    let name: String
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(name)
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 14)
                .frame(height: 32)
                .background(selected ? Theme.green : Color(red: 0.19, green: 0.19, blue: 0.19))
                .foregroundStyle(selected ? .black : .white)
                .clipShape(Capsule())
                .expandedHitArea(horizontal: 4, vertical: 8)
        }
        .buttonStyle(PressableStyle())
    }
}

struct JacketView: View {
    @EnvironmentObject var library: LibraryStore
    let track: Track
    var size: CGFloat = 48
    var radius: CGFloat = 4
    var body: some View {
        Group {
            if let image = library.artworkImage(for: track) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    MeshGradient(width: 3, height: 3, points: [
                        [0, 0], [0.5, 0], [1, 0],
                        [0, 0.5], [0.5, 0.5], [1, 0.5],
                        [0, 1], [0.5, 1], [1, 1]
                    ], colors: [
                        Color(hue: track.hue, saturation: 0.45, brightness: 0.55),
                        Color(hue: track.hue + 0.06, saturation: 0.5, brightness: 0.42),
                        Color(hue: track.hue - 0.05, saturation: 0.4, brightness: 0.3),
                        Color(hue: track.hue + 0.03, saturation: 0.55, brightness: 0.48),
                        Color(hue: track.hue, saturation: 0.38, brightness: 0.62),
                        Color(hue: track.hue - 0.08, saturation: 0.45, brightness: 0.34),
                        Color(hue: track.hue - 0.03, saturation: 0.42, brightness: 0.26),
                        Color(hue: track.hue + 0.05, saturation: 0.48, brightness: 0.38),
                        Color(hue: track.hue, saturation: 0.35, brightness: 0.2)
                    ])
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.3, weight: .medium))
                        .foregroundStyle(.white.opacity(0.5))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius))
        .overlay(RoundedRectangle(cornerRadius: radius).stroke(Theme.hairline, lineWidth: 0.5))
    }
}

struct TrackRow: View {
    let track: Track
    var isCurrent: Bool = false
    var body: some View {
        HStack(spacing: 12) {
            JacketView(track: track, size: 44, radius: 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(isCurrent ? Theme.green : .white)
                    .lineLimit(1)
                Text(track.artist)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.sub)
                    .lineLimit(1)
            }
            Spacer()
            if track.liked {
                Image(systemName: "heart.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.green)
            }
            Text(track.durationText)
                .font(.system(size: 13))
                .foregroundStyle(Theme.sub)
        }
        .fullRowHitArea(minHeight: 58)
    }
}

struct ShelfCard: View {
    let track: Track
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            JacketView(track: track, size: 148, radius: 10)
                .shadow(color: .black.opacity(0.35), radius: 10, y: 5)
            Text(track.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            Text(track.artist)
                .font(.system(size: 12))
                .foregroundStyle(Theme.sub)
                .lineLimit(1)
        }
        .frame(width: 148, alignment: .leading)
        .expandedHitArea(6)
    }
}

/// プレイリスト用2x2コラージュ
struct PlaylistCoverView: View {
    @EnvironmentObject var library: LibraryStore
    let playlist: Playlist
    var size: CGFloat = 56
    var body: some View {
        let tracks = library.tracks(in: playlist)
        Group {
            if tracks.count >= 4 {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        JacketView(track: tracks[0], size: size / 2, radius: 0)
                        JacketView(track: tracks[1], size: size / 2, radius: 0)
                    }
                    HStack(spacing: 0) {
                        JacketView(track: tracks[2], size: size / 2, radius: 0)
                        JacketView(track: tracks[3], size: size / 2, radius: 0)
                    }
                }
            } else if let first = tracks.first {
                JacketView(track: first, size: size, radius: 4)
            } else {
                ZStack {
                    Theme.card
                    Image(systemName: "music.note.list")
                        .foregroundStyle(Theme.sub)
                }
                .frame(width: size, height: size)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

/// 空状態（初回起動・曲なし）
struct EmptyStateView: View {
    var title: String = "まだ曲がありません"
    var message: String = "取り込みタブからファイルやYouTubeリンクで\n最初の1曲を追加してね"
    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle().fill(Color.white.opacity(0.06)).frame(width: 88, height: 88)
                Image(systemName: "music.note")
                    .font(.system(size: 34, weight: .medium))
                    .foregroundStyle(Theme.sub)
            }
            Text(title).font(.system(size: 19, weight: .bold)).foregroundStyle(.white)
            Text(message)
                .font(.system(size: 14)).foregroundStyle(Theme.sub)
                .multilineTextAlignment(.center).lineSpacing(3)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 56)
    }
}
