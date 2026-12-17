import SwiftUI
import WidgetKit
import ActivityKit

/// ホーム画面ウィジェット＋Live Activity。
/// 無料サイドロード署名ではApp Groupのプロビジョニングが不確実なため、
/// 共有コンテナは使わない。ウィジェットはディープリンクのランチャー、
/// 再生中の曲情報はLive Activity（アプリから直接更新）で出す。

@main
struct MyMusicWidgetBundle: WidgetBundle {
    var body: some Widget {
        MyMusicLauncherWidget()
        NowPlayingLiveActivity()
    }
}

// MARK: - ランチャーウィジェット
struct LauncherEntry: TimelineEntry {
    var date: Date
}

struct LauncherProvider: TimelineProvider {
    func placeholder(in context: Context) -> LauncherEntry {
        LauncherEntry(date: Date())
    }
    func getSnapshot(in context: Context,
                     completion: @escaping (LauncherEntry) -> Void) {
        completion(LauncherEntry(date: Date()))
    }
    func getTimeline(in context: Context,
                     completion: @escaping (Timeline<LauncherEntry>) -> Void) {
        completion(Timeline(entries: [LauncherEntry(date: Date())],
                            policy: .never))
    }
}

struct MyMusicLauncherWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "MyMusicLauncher",
                            provider: LauncherProvider()) { _ in
            LauncherView()
        }
        .configurationDisplayName("MyMusic")
        .description("お気に入りやライブラリをすぐ再生")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct LauncherView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "music.note")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Color(red: 0.12, green: 0.84, blue: 0.38))
                Text("MyMusic")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
            }
            if family == .systemMedium {
                HStack(spacing: 10) {
                    launcherLink("お気に入り", icon: "heart.fill",
                                 url: "mymusic://play-liked")
                    launcherLink("シャッフル", icon: "shuffle",
                                 url: "mymusic://shuffle-library")
                    launcherLink("再生中", icon: "play.fill",
                                 url: "mymusic://now-playing")
                }
            } else {
                launcherLink("お気に入りを再生", icon: "heart.fill",
                             url: "mymusic://play-liked")
                launcherLink("シャッフル再生", icon: "shuffle",
                             url: "mymusic://shuffle-library")
            }
            Spacer(minLength: 0)
        }
        .containerBackground(Color(red: 0.07, green: 0.07, blue: 0.08),
                             for: .widget)
    }

    private func launcherLink(_ title: String, icon: String,
                              url: String) -> some View {
        Link(destination: URL(string: url)!) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .bold))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(Color.white.opacity(0.14), in: Capsule())
        }
    }
}

// MARK: - Live Activity / Dynamic Island
struct NowPlayingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NowPlayingAttributes.self) { context in
            // ロック画面
            HStack(spacing: 12) {
                Image(systemName: context.state.isPlaying
                      ? "waveform" : "pause.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color(red: 0.12, green: 0.84, blue: 0.38))
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.state.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(context.state.artist)
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1)
                    if context.state.isPlaying {
                        ProgressView(timerInterval: context.state.startedAt...context.state.endsAt,
                                     countsDown: false) {
                            EmptyView()
                        } currentValueLabel: {
                            EmptyView()
                        }
                        .tint(Color(red: 0.12, green: 0.84, blue: 0.38))
                    }
                }
                Spacer()
            }
            .padding(14)
            .activityBackgroundTint(Color(red: 0.07, green: 0.07, blue: 0.08))
            .activitySystemActionForegroundColor(.white)
            .widgetURL(URL(string: "mymusic://now-playing"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "music.note")
                        .foregroundStyle(Color(red: 0.12, green: 0.84, blue: 0.38))
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 1) {
                        Text(context.state.title)
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(1)
                        Text(context.state.artist)
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.65))
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Image(systemName: context.state.isPlaying
                          ? "waveform" : "pause.fill")
                        .foregroundStyle(.white)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if context.state.isPlaying {
                        ProgressView(timerInterval: context.state.startedAt...context.state.endsAt,
                                     countsDown: false) {
                            EmptyView()
                        } currentValueLabel: {
                            EmptyView()
                        }
                        .tint(Color(red: 0.12, green: 0.84, blue: 0.38))
                    }
                }
            } compactLeading: {
                Image(systemName: "music.note")
                    .foregroundStyle(Color(red: 0.12, green: 0.84, blue: 0.38))
            } compactTrailing: {
                Image(systemName: context.state.isPlaying
                      ? "waveform" : "pause.fill")
                    .foregroundStyle(.white)
            } minimal: {
                Image(systemName: "music.note")
                    .foregroundStyle(Color(red: 0.12, green: 0.84, blue: 0.38))
            }
            .widgetURL(URL(string: "mymusic://now-playing"))
            .keylineTint(Color(red: 0.12, green: 0.84, blue: 0.38))
        }
    }
}
