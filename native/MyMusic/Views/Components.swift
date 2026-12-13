import SwiftUI

enum Theme {
    static let bg = Color(red: 0.07, green: 0.07, blue: 0.07)       // #121212
    static let card = Color(red: 0.094, green: 0.094, blue: 0.094)  // #181818
    static let sub = Color(red: 0.65, green: 0.65, blue: 0.65)      // #a7a7a7
    static let green = Color(red: 0.12, green: 0.84, blue: 0.38)    // #1ed760
}

struct JacketView: View {
    let track: Track
    var size: CGFloat = 48
    var radius: CGFloat = 4
    var body: some View {
        ZStack {
            LinearGradient(colors: [track.color, track.color.opacity(0.45)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: "music.note")
                .font(.system(size: size * 0.38, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius))
    }
}

struct TrackRow: View {
    let track: Track
    var isCurrent: Bool = false
    var body: some View {
        HStack(spacing: 12) {
            JacketView(track: track)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.system(size: 16))
                    .foregroundStyle(isCurrent ? Theme.green : .white)
                    .lineLimit(1)
                Text(track.artist)
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.sub)
                    .lineLimit(1)
            }
            Spacer()
            Text(track.durationText)
                .font(.system(size: 13))
                .foregroundStyle(Theme.sub)
        }
        .frame(minHeight: 64)
        .contentShape(Rectangle())
    }
}

struct ShelfCard: View {
    let track: Track
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            JacketView(track: track, size: 148, radius: 8)
            Text(track.title)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(2)
            Text(track.artist)
                .font(.system(size: 12))
                .foregroundStyle(Theme.sub)
                .lineLimit(1)
        }
        .frame(width: 148, alignment: .leading)
    }
}
