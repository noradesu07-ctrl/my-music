import SwiftUI
import UIKit

/// 触覚フィードバック。sensoryFeedbackで書けない文脈
/// （ジェスチャ閾値・メニュー・非同期完了）用。鳴らしすぎない。
enum Haptics {
    static func light() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func medium() { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
    static func selection() { UISelectionFeedbackGenerator().selectionChanged() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    static func error() { UINotificationFeedbackGenerator().notificationOccurred(.error) }
}

extension Notification.Name {
    /// 自前タブバーの再タップ（object: タブ番号Int）→ 最上部スクロール等
    static let myMusicTabReselect = Notification.Name("myMusicTabReselect")
    /// 自前タブバーでタブ選択（object: タブ番号Int）
    static let myMusicTabSelect = Notification.Name("myMusicTabSelect")
}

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
    /// 当たり判定をinset分だけ実際に広げる（見た目・レイアウトは不変）。
    /// paddingで広げた矩形にcontentShapeを付け、負paddingで戻す。
    /// 戻した後の矩形がcontentShapeの範囲を保持するので、inset分タップできる。
    func expandedHitArea(_ inset: CGFloat = 8) -> some View {
        padding(inset)
            .contentShape(Rectangle())
            .padding(-inset)
    }
    func expandedHitArea(horizontal: CGFloat, vertical: CGFloat) -> some View {
        padding(.horizontal, horizontal)
            .padding(.vertical, vertical)
            .contentShape(Rectangle())
            .padding(.horizontal, -horizontal)
            .padding(.vertical, -vertical)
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
        Button {
            if !selected { Haptics.selection() }
            action()
        } label: {
            Text(name)
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 14)
                .frame(height: 44)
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
    /// trueなら親のフレームに追従する（matchedGeometry遷移で伸縮させる用）
    var flexible: Bool = false
    @State private var remoteImage: UIImage? = nil

    /// オンラインジャケットのメモリキャッシュ（再表示でちらつかせない）
    private static let remoteCache = NSCache<NSString, UIImage>()

    private var remoteURL: URL? {
        guard let string = track.artworkURLString, !string.isEmpty else { return nil }
        // 一覧表示では小さい画像で十分。YTMのサイズ指定を落として軽くする
        let small = string.replacingOccurrences(
            of: #"=w\d+-h\d+"#, with: "=w226-h226", options: .regularExpression)
        return URL(string: small)
    }

    var body: some View {
        Group {
            if let image = library.artworkImage(for: track, maxPixel: Int(size * 3)) ?? remoteImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [
                        Color(hue: track.hue, saturation: 0.45, brightness: 0.5),
                        Color(hue: track.hue + 0.05, saturation: 0.5, brightness: 0.28),
                    ], startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.3, weight: .medium))
                        .foregroundStyle(.white.opacity(0.5))
                }
            }
        }
        .frame(width: flexible ? nil : size, height: flexible ? nil : size)
        .frame(maxWidth: flexible ? .infinity : nil, maxHeight: flexible ? .infinity : nil)
        .clipShape(RoundedRectangle(cornerRadius: radius))
        .overlay(RoundedRectangle(cornerRadius: radius).stroke(Theme.hairline, lineWidth: 0.5))
        .task(id: remoteURL?.absoluteString) {
            // ローカルジャケットが無い曲（おすすめ・ストリーミング）はURLから取得
            guard track.artworkFileName == nil, let url = remoteURL else { return }
            let key = url.absoluteString as NSString
            if let cached = Self.remoteCache.object(forKey: key) {
                remoteImage = cached
                return
            }
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let image = UIImage(data: data) else { return }
            Self.remoteCache.setObject(image, forKey: key)
            remoteImage = image
        }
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
