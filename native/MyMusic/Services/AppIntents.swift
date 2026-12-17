import Foundation
import AppIntents

/// App Shortcuts（ショートカットアプリ / Siri / Spotlight）用の操作。
/// 実際の再生はアプリ本体と同じPlayerManager.sharedを使う。

struct TogglePlayIntent: AppIntent {
    static var title: LocalizedStringResource = "再生／一時停止"
    static var description = IntentDescription("MyMusicの再生と一時停止を切り替えます")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        if PlayerManager.shared.current != nil {
            PlayerManager.shared.toggle()
        }
        return .result()
    }
}

struct NextTrackIntent: AppIntent {
    static var title: LocalizedStringResource = "次の曲"
    static var description = IntentDescription("MyMusicで次の曲へ進みます")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        PlayerManager.shared.next()
        return .result()
    }
}

struct PreviousTrackIntent: AppIntent {
    static var title: LocalizedStringResource = "前の曲"
    static var description = IntentDescription("MyMusicで前の曲へ戻ります")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        PlayerManager.shared.previous(forceTrack: true)
        return .result()
    }
}

struct PlayLikedIntent: AppIntent {
    static var title: LocalizedStringResource = "お気に入りを再生"
    static var description = IntentDescription("MyMusicのお気に入りをシャッフル再生します")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        let favorites = LibraryStore.shared.favorites
        if let first = favorites.randomElement() {
            PlayerManager.shared.shuffle = true
            PlayerManager.shared.play(first, in: favorites)
        }
        return .result()
    }
}

struct PlayLibraryShuffleIntent: AppIntent {
    static var title: LocalizedStringResource = "ライブラリをシャッフル再生"
    static var description = IntentDescription("MyMusicのライブラリ全体をシャッフル再生します")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        let tracks = LibraryStore.shared.tracks
        if let first = tracks.randomElement() {
            PlayerManager.shared.shuffle = true
            PlayerManager.shared.play(first, in: tracks)
        }
        return .result()
    }
}

struct MyMusicShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: PlayLikedIntent(),
                    phrases: ["\(.applicationName)でお気に入りを再生"],
                    shortTitle: "お気に入りを再生",
                    systemImageName: "heart.fill")
        AppShortcut(intent: PlayLibraryShuffleIntent(),
                    phrases: ["\(.applicationName)をシャッフル再生"],
                    shortTitle: "シャッフル再生",
                    systemImageName: "shuffle")
        AppShortcut(intent: TogglePlayIntent(),
                    phrases: ["\(.applicationName)を再生／一時停止"],
                    shortTitle: "再生／一時停止",
                    systemImageName: "playpause.fill")
        AppShortcut(intent: NextTrackIntent(),
                    phrases: ["\(.applicationName)で次の曲"],
                    shortTitle: "次の曲",
                    systemImageName: "forward.fill")
    }
}
