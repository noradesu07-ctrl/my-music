import Foundation
import SwiftUI

struct Track: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var title: String
    var artist: String
    var album: String = ""
    var fileName: String? = nil          // Documents内ファイル名。nilはデモ曲
    var duration: Double = 0
    var lyrics: [LyricLine] = []
    var hue: Double = 0.6                // ジャケット代わりの色相（デモ用）

    var color: Color { Color(hue: hue, saturation: 0.55, brightness: 0.75) }
    var durationText: String {
        let s = Int(duration)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct LyricLine: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var time: Double
    var text: String
}

extension Track {
    static let demo: [Track] = [
        Track(title: "みかんハート", artist: "C&K", album: "みかんハート", duration: 322, lyrics: [
            LyricLine(time: 12.16, text: "人を好きになる怖さと幸せを知って"),
            LyricLine(time: 37.08, text: "見た事のない自分と初めて出会った"),
        ], hue: 0.58),
        Track(title: "Gamble", artist: "清水翔太", album: "NATURALLY", duration: 315, lyrics: [
            LyricLine(time: 18.24, text: "まるで Gamble"),
            LyricLine(time: 22.0, text: "ハイリスクハイリターン"),
            LyricLine(time: 26.0, text: "でももっと愛したい"),
        ], hue: 0.55),
        Track(title: "366日", artist: "川崎鷹也", album: "366日", duration: 321, lyrics: [
            LyricLine(time: 14.60, text: "それでもいい"),
        ], hue: 0.08),
        Track(title: "魔法の絨毯", artist: "川崎鷹也", album: "魔法の絨毯", duration: 260, hue: 0.35),
        Track(title: "片想い", artist: "miwa", album: "片想い", duration: 290, hue: 0.92),
        Track(title: "恋だろ", artist: "wacci", album: "恋だろ", duration: 270, hue: 0.12),
    ]
}
