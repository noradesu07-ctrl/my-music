import Foundation
import ActivityKit

/// Live Activity / Dynamic Island用の属性。
/// アプリ本体側（MyMusic/Services/NowPlayingActivity.swift）にも
/// 同じ定義がある。変更する時は両方を揃えること。
struct NowPlayingAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var title: String
        var artist: String
        var isPlaying: Bool
        var startedAt: Date
        var endsAt: Date
    }
    var appName: String
}
