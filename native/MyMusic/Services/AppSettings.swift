import Foundation

/// フェーズ3の設定群。UserDefaults直読み（@AppStorageと同じキー）で
/// サービス層からも参照できるようにする。既定値は各プロパティに集約。
enum AppSettings {
    private static func bool(_ key: String, default value: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? value
    }
    private static func setBool(_ key: String, _ value: Bool) {
        UserDefaults.standard.set(value, forKey: key)
    }

    /// Smart Shuffle：シャッフル再生にYTM関連曲を混ぜる
    static var smartShuffle: Bool {
        get { bool("smartShuffleEnabled", default: false) }
        set { setBool("smartShuffleEnabled", newValue) }
    }
    /// Enhance：プレイリスト下部におすすめ追加欄を出す
    static var enhance: Bool {
        get { bool("enhanceEnabled", default: true) }
        set { setBool("enhanceEnabled", newValue) }
    }
    /// Fewer repeats：直近再生した曲をシャッフルで避ける（既定ON）
    static var fewerRepeats: Bool {
        get { bool("fewerRepeatsEnabled", default: true) }
        set { setBool("fewerRepeatsEnabled", newValue) }
    }
    /// AI DJ：推薦シーケンス＋TTSコメント
    static var aiDJ: Bool {
        get { bool("aiDJEnabled", default: false) }
        set { setBool("aiDJEnabled", newValue) }
    }
    /// Canvas代替：再生画面ジャケットのアニメーション
    static var canvas: Bool {
        get { bool("canvasEnabled", default: true) }
        set { setBool("canvasEnabled", newValue) }
    }
    /// 歌詞翻訳を表示する
    static var lyricsTranslation: Bool {
        get { bool("lyricsTranslationEnabled", default: false) }
        set { setBool("lyricsTranslationEnabled", newValue) }
    }
    /// データセーバー：関連曲取得・先読み・Qobuzを止め、低音質で再生
    static var dataSaver: Bool {
        get { bool("dataSaverEnabled", default: false) }
        set { setBool("dataSaverEnabled", newValue) }
    }
    /// オフラインモード：ストリーミング再生と通信取得を止める
    static var offlineMode: Bool {
        get { bool("offlineModeEnabled", default: false) }
        set { setBool("offlineModeEnabled", newValue) }
    }

    // MARK: - 音質（0=節約 1=標準 2=高音質）
    static var qualityWifi: Int {
        get { quality("qualityWifi", default: 2) }
        set { UserDefaults.standard.set(min(max(newValue, 0), 2), forKey: "qualityWifi") }
    }
    static var qualityCellular: Int {
        get { quality("qualityCellular", default: 1) }
        set { UserDefaults.standard.set(min(max(newValue, 0), 2), forKey: "qualityCellular") }
    }
    static var qualityDownload: Int {
        get { quality("qualityDownload", default: 2) }
        set { UserDefaults.standard.set(min(max(newValue, 0), 2), forKey: "qualityDownload") }
    }
    private static func quality(_ key: String, default value: Int) -> Int {
        let v = UserDefaults.standard.object(forKey: key) as? Int ?? value
        return min(max(v, 0), 2)
    }

    /// 現在の回線（NetworkMonitorがUserDefaultsへ書く）に応じた再生音質。
    /// データセーバーONなら回線によらず節約。
    static var effectiveStreamingQuality: Int {
        if dataSaver { return 0 }
        let expensive = UserDefaults.standard.bool(forKey: "networkIsExpensive")
        return expensive ? qualityCellular : qualityWifi
    }

    /// クロスフェード秒数（0=オフ、最大12秒）
    static var crossfadeSeconds: Double {
        get {
            let v = UserDefaults.standard.object(forKey: "crossfadeSeconds") as? Double ?? 0
            return min(max(v, 0), 12)
        }
        set { UserDefaults.standard.set(min(max(newValue, 0), 12), forKey: "crossfadeSeconds") }
    }
    /// ギャップレス：次曲を先読みして曲間を詰める（既定ON）
    static var gapless: Bool {
        get { bool("gaplessEnabled", default: true) }
        set { setBool("gaplessEnabled", newValue) }
    }

    /// 通信を伴う推薦取得をしてよいか
    static var canFetchRecommendations: Bool { !offlineMode && !dataSaver }
}
