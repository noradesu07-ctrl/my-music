import Foundation
import ActivityKit

/// Live Activity / Dynamic Island用の属性。
/// ウィジェット拡張側（MyMusicWidget/NowPlayingActivityAttributes.swift）にも
/// 同じ定義がある。変更する時は両方を揃えること。
struct NowPlayingAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var title: String
        var artist: String
        var isPlaying: Bool
        var startedAt: Date   // 再生位置0に相当する時刻（進捗表示用）
        var endsAt: Date
    }
    var appName: String
}

/// 再生中のLive Activityを管理する。曲・再生状態・位置が大きく
/// 変わった時だけ更新し、毎秒の更新はしない（進捗は時刻から描く）。
@MainActor
final class LiveActivityManager {
    static let shared = LiveActivityManager()
    private var activity: Activity<NowPlayingAttributes>? = nil
    private var lastKey: String = ""
    private var lastStartedAt: Date? = nil

    func update(title: String, artist: String, isPlaying: Bool,
                position: Double, duration: Double) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        guard duration > 0 else { return }
        let now = Date()
        let startedAt = now.addingTimeInterval(-max(position, 0))
        let endsAt = startedAt.addingTimeInterval(duration)
        let key = title + "\u{1}" + artist + "\u{1}" + (isPlaying ? "1" : "0")
        // 同じ曲・同じ状態で位置もほぼ同じなら更新しない
        if key == lastKey, let last = lastStartedAt,
           abs(last.timeIntervalSince(startedAt)) < 2 {
            return
        }
        lastKey = key
        lastStartedAt = startedAt
        let state = NowPlayingAttributes.ContentState(
            title: title, artist: artist, isPlaying: isPlaying,
            startedAt: startedAt, endsAt: endsAt)
        let content = ActivityContent(state: state,
                                      staleDate: endsAt.addingTimeInterval(60))
        if let activity {
            Task { await activity.update(content) }
        } else {
            let attributes = NowPlayingAttributes(appName: "MyMusic")
            activity = try? Activity.request(attributes: attributes,
                                             content: content)
        }
    }

    func end() {
        lastKey = ""
        lastStartedAt = nil
        guard let activity else { return }
        self.activity = nil
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }
}
