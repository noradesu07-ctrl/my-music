import SwiftUI

/// キュー画面：次に再生（並び替え・削除）／履歴タブ
struct QueueView: View {
    @EnvironmentObject var player: PlayerManager
    @EnvironmentObject var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var tab = 0   // 0 次に再生 / 1 履歴
    @State private var editMode: EditMode = .inactive
    @State private var showClearHistory = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $tab) {
                    Text("次に再生").tag(0)
                    Text("履歴").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if tab == 0 {
                    queueList
                } else {
                    historyList
                }
            }
            .background(ScreenBackground())
            .navigationTitle("キュー")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if tab == 0 {
                        Button(editMode == .active ? "完了" : "並び替え") {
                            Haptics.medium()
                            withAnimation {
                                editMode = editMode == .active ? .inactive : .active
                            }
                        }
                        .disabled(player.upcomingTracks.count < 2)
                    } else if !library.history.isEmpty {
                        Button("全て消す", role: .destructive) {
                            showClearHistory = true
                        }
                    }
                }
            }
            .environment(\.editMode, $editMode)
            .confirmationDialog("再生履歴を全て消しますか？",
                                isPresented: $showClearHistory,
                                titleVisibility: .visible) {
                Button("全て消す", role: .destructive) { library.clearHistory() }
                Button("キャンセル", role: .cancel) {}
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - 次に再生
    private var queueList: some View {
        List {
            if let current = player.current {
                Section {
                    TrackRow(track: current, isCurrent: true)
                        .plainRow()
                } header: {
                    Text("再生中").foregroundStyle(Theme.sub)
                }
            }
            Section {
                if player.upcomingTracks.isEmpty {
                    Text(player.autoplayEnabled
                         ? "次の曲はありません。終わったら似た曲が続くよ（Autoplay）"
                         : "次の曲はありません")
                        .font(.system(size: 13)).foregroundStyle(Theme.sub)
                        .plainRow()
                } else {
                    ForEach(Array(player.upcomingTracks.enumerated()),
                            id: \.offset) { index, track in
                        TrackRow(track: track)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            // 並び替えモード中は再生しない（誤タップ防止）。
                            // スワイプ操作はタップとして扱われない。
                            guard editMode != .active else { return }
                            player.playUpcoming(at: index)
                        }
                        .plainRow()
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                Haptics.medium()
                                player.removeUpcoming(atOffsets: IndexSet([index]))
                            } label: {
                                Label("キューから外す", systemImage: "minus.circle")
                            }
                            .tint(.red)
                        }
                        .contextMenu {
                            Button { Haptics.selection(); player.playNext(track) } label: {
                                Label("次に再生", systemImage: "text.line.first.and.arrowtriangle.forward")
                            }
                            Button { player.startRadio(from: track) } label: {
                                Label("曲ラジオを開始", systemImage: "dot.radiowaves.left.and.right")
                            }
                            Button(role: .destructive) {
                                player.removeUpcoming(atOffsets: IndexSet([index]))
                            } label: {
                                Label("キューから外す", systemImage: "minus.circle")
                            }
                        }
                    }
                    .onMove { source, destination in
                        Haptics.medium()
                        player.moveUpcoming(from: source, to: destination)
                    }
                    .onDelete { offsets in
                        player.removeUpcoming(atOffsets: offsets)
                    }
                }
            } header: {
                HStack {
                    Text("次に再生").foregroundStyle(Theme.sub)
                    Spacer()
                    if !player.upcomingTracks.isEmpty {
                        Button("キューを空にする") { player.clearUpcoming() }
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.green)
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    // MARK: - 履歴
    private var historyList: some View {
        List {
            if library.history.isEmpty {
                EmptyStateView(title: "履歴はまだありません",
                               message: "曲を聴くとここに残るよ")
                    .plainRow()
            } else {
                ForEach(library.history) { entry in
                    HStack(spacing: 12) {
                            JacketView(track: entry.snapshotTrack, size: 44, radius: 5)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.title)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(.white).lineLimit(1)
                                Text(entry.artist)
                                    .font(.system(size: 13))
                                    .foregroundStyle(Theme.sub).lineLimit(1)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(entry.playedAt.formatted(
                                    date: .abbreviated, time: .shortened))
                                    .font(.system(size: 11)).foregroundStyle(Theme.sub)
                                Text(entry.completed
                                     ? "最後まで再生"
                                     : "\(Int(entry.completionRate * 100))%再生")
                                    .font(.system(size: 11)).foregroundStyle(Theme.sub)
                            }
                    }
                    .fullRowHitArea(minHeight: 58)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        let track = library.track(for: entry)
                        player.play(track, in: [track])
                    }
                    .plainRow()
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            library.deleteHistoryEntry(entry)
                        } label: {
                            Label("履歴から消す", systemImage: "trash")
                        }
                        .tint(.red)
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }
}
