import SwiftUI
import UIKit

/// ジャケット画像から抽出した色パレット（再生画面・歌詞カード・全画面歌詞で共用）
struct ArtworkPalette: Equatable {
    var hue: Double          // 0...1
    var saturation: Double   // 0...1 (HSL)
    var lightness: Double    // 0...1 (HSL)
    var isAchromatic: Bool   // 無彩色ジャケット（グレー扱い）

    /// 再生画面グラデーション上部：同じ色相を暗く落とした色
    var backgroundTop: Color {
        hsl(hue: hue, saturation: clampedSaturation * 0.9,
            lightness: isAchromatic ? 0.20 : 0.30)
    }
    /// 再生画面グラデーション中部
    var backgroundMid: Color {
        hsl(hue: hue, saturation: clampedSaturation * 0.8,
            lightness: isAchromatic ? 0.10 : 0.15)
    }
    /// 全画面歌詞グラデーション上部
    var fullscreenTop: Color {
        hsl(hue: hue, saturation: clampedSaturation * 0.9,
            lightness: isAchromatic ? 0.18 : 0.26)
    }
    /// 歌詞カード：同じ色相・明度0.64の単色（黒文字が読める明るさ）
    var lyricsCard: Color {
        hsl(hue: hue, saturation: isAchromatic ? 0 : clampedSaturation,
            lightness: 0.64)
    }

    private var clampedSaturation: Double {
        min(0.62, max(0.28, saturation))
    }

    private func hsl(hue: Double, saturation: Double, lightness: Double) -> Color {
        let h = hue - floor(hue)
        let c = (1 - abs(2 * lightness - 1)) * saturation
        let x = c * (1 - abs((h * 6).truncatingRemainder(dividingBy: 2) - 1))
        let m = lightness - c / 2
        let rgb: (Double, Double, Double)
        switch h * 6 {
        case ..<1: rgb = (c, x, 0)
        case ..<2: rgb = (x, c, 0)
        case ..<3: rgb = (0, c, x)
        case ..<4: rgb = (0, x, c)
        case ..<5: rgb = (x, 0, c)
        default: rgb = (c, 0, x)
        }
        return Color(red: rgb.0 + m, green: rgb.1 + m, blue: rgb.2 + m)
    }
}

/// ジャケットのドミナントカラー抽出（Web版v21と同じ方式：
/// 40x40に縮小 → 色相ヒストグラムを彩度×明度で重み付け → 勝ち色相を採用）
enum ArtworkColor {
    private static var cache: [String: ArtworkPalette] = [:]
    private static let lock = NSLock()

    static func palette(for track: Track, image: UIImage?) -> ArtworkPalette {
        let key = track.id.uuidString + "/" + (track.artworkFileName ?? "none")
        lock.lock()
        if let cached = cache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let palette = image.map(extract) ?? ArtworkPalette(
            hue: track.hue, saturation: 0.45, lightness: 0.4, isAchromatic: false)
        lock.lock()
        cache[key] = palette
        lock.unlock()
        return palette
    }

    /// ジャケット差し替え時にキャッシュを捨てる
    static func invalidate(trackID: UUID) {
        lock.lock()
        cache = cache.filter { !$0.key.hasPrefix(trackID.uuidString) }
        lock.unlock()
    }

    static func extract(_ image: UIImage) -> ArtworkPalette {
        let side = 40
        guard let cgImage = image.cgImage else {
            return ArtworkPalette(hue: 0, saturation: 0, lightness: 0.4, isAchromatic: true)
        }
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels, width: side, height: side, bitsPerComponent: 8,
            bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return ArtworkPalette(hue: 0, saturation: 0, lightness: 0.4, isAchromatic: true)
        }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))

        // 色相36ビン（10度刻み）。重み = 彩度 × 明度(Value)
        struct Bin { var weight = 0.0; var sin = 0.0; var cos = 0.0
                     var saturation = 0.0; var lightness = 0.0 }
        var bins = [Bin](repeating: Bin(), count: 36)
        var luminanceSum = 0.0
        var saturationSum = 0.0
        let total = Double(side * side)

        for i in 0..<(side * side) {
            let r = Double(pixels[i * 4]) / 255
            let g = Double(pixels[i * 4 + 1]) / 255
            let b = Double(pixels[i * 4 + 2]) / 255
            let maxV = max(r, g, b)
            let minV = min(r, g, b)
            let lightness = (maxV + minV) / 2
            luminanceSum += 0.2126 * r + 0.7152 * g + 0.0722 * b
            guard maxV > minV else { continue }
            let delta = maxV - minV
            let saturation = lightness > 0.5
                ? delta / (2 - maxV - minV)
                : delta / (maxV + minV)
            saturationSum += saturation
            // 無彩色・真っ黒・真っ白に近い画素は色相投票から外す
            guard saturation >= 0.12, lightness >= 0.04, lightness <= 0.96 else { continue }
            var hue: Double
            if maxV == r {
                hue = (g - b) / delta + (g < b ? 6 : 0)
            } else if maxV == g {
                hue = (b - r) / delta + 2
            } else {
                hue = (r - g) / delta + 4
            }
            hue /= 6
            let weight = saturation * maxV
            let binIndex = min(35, Int(hue * 36))
            bins[binIndex].weight += weight
            bins[binIndex].sin += sin(hue * 2 * .pi) * weight
            bins[binIndex].cos += cos(hue * 2 * .pi) * weight
            bins[binIndex].saturation += saturation * weight
            bins[binIndex].lightness += lightness * weight
        }

        let averageSaturation = saturationSum / total
        guard let winner = bins.max(by: { $0.weight < $1.weight }),
              winner.weight / total >= 0.02, averageSaturation >= 0.08 else {
            // 無彩色ジャケット → 平均輝度のグレー
            let gray = min(0.6, max(0.15, luminanceSum / total))
            return ArtworkPalette(hue: 0, saturation: 0, lightness: gray, isAchromatic: true)
        }
        var hue = atan2(winner.sin, winner.cos) / (2 * .pi)
        if hue < 0 { hue += 1 }
        return ArtworkPalette(
            hue: hue,
            saturation: winner.saturation / winner.weight,
            lightness: winner.lightness / winner.weight,
            isAchromatic: false)
    }
}
