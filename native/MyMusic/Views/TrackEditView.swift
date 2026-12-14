import SwiftUI

/// 曲編集：候補選択・歌詞再取得・タイミング手動補正・アライメント・削除
struct TrackEditView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var player: PlayerManager
    @Environment(\.dismiss) private var dismiss
    @State var track: Track
    @State private var candidates: [MetadataCandidate] = []
    @State private var busy = false
    @State private var status = ""
    @State private var aligner = CoreMLAligner()
    @State private var modelProgress: Double? = nil
    @State private var alignProgress: Double? = nil
    @State private var alignTask: Task<Void, Never>? = nil

    var body: some View {
        NavigationStack {
            Form {
                Section("基本情報") {
                    HStack {
                        JacketView(track: track, size: 64, radius: 8)
                        VStack(alignment: .leading) {
                            Text(track.title).font(.headline)
                            Text(track.artist).foregroundStyle(.secondary)
                            if !track.album.isEmpty {
                                Text(track.album).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    TextField("タイトル", text: $track.title)
                    TextField("アーティスト", text: $track.artist)
                    TextField("アルバム", text: $track.album)
                    TextField("ジャンル", text: $track.genre)
                }

                Section("候補") {
                    Button(busy ? "検索中…" : "候補を検索") {
                        Task { await searchCandidates() }
                    }
                    .disabled(busy)
                    ForEach(candidates) { candidate in
                        Button { Task { await applyCandidate(candidate) } } label: {
                            HStack {
                                if let url = candidate.artworkURL {
                                    AsyncImage(url: url) { image in
                                        image.resizable().scaledToFill()
                                    } placeholder: { Theme.card }
                                    .frame(width: 48, height: 48)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(candidate.title).foregroundStyle(.primary)
                                    Text("\(candidate.artist) ・ \(candidate.album)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(candidate.durationText).font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(minHeight: 52)
                            .expandedHitArea(horizontal: 8, vertical: 6)
                        }
                    }
                }

                Section("歌詞") {
                    Text(track.lyrics.isEmpty ? "同期歌詞なし" : "同期歌詞 \(track.lyrics.count)行")
                        .foregroundStyle(.secondary)
                    Button(busy ? "取得中…" : "歌詞を再取得") {
                        Task { await refetchLyrics() }
                    }
                    .disabled(busy)
                    VStack(alignment: .leading) {
                        Text("タイミング補正 \(String(format: "%+.1f", track.lyricOffset))秒")
                        Slider(value: $track.lyricOffset, in: -5...5, step: 0.1)
                        HStack {
                            Button("-0.5秒") { track.lyricOffset -= 0.5 }
                                .expandedHitArea(horizontal: 14, vertical: 14)
                            Spacer()
                            Button("リセット") { track.lyricOffset = 0 }
                                .expandedHitArea(horizontal: 14, vertical: 14)
                            Spacer()
                            Button("+0.5秒") { track.lyricOffset += 0.5 }
                                .expandedHitArea(horizontal: 14, vertical: 14)
                        }
                        .font(.caption)
                    }
                }

                Section("AIタイミング修正") {
                    if aligner.isModelReady {
                        if let alignProgress {
                            ProgressView(value: alignProgress)
                            Button("キャンセル", role: .destructive) { alignTask?.cancel() }
                        } else {
                            Button("アライメントを実行") {
                                alignTask = Task { await runAlignment() }
                            }
                            .disabled(busy)
                        }
                    } else {
                        Text("モデル未ダウンロード（Demucs 約34MB + MMS-FA 約582MB、Wi-Fi推奨）")
                            .font(.caption).foregroundStyle(.secondary)
                        if let modelProgress {
                            ProgressView(value: modelProgress)
                        } else {
                            Button("モデルをダウンロード") { Task { await downloadModels() } }
                        }
                    }
                }

                if !status.isEmpty {
                    Section { Text(status).font(.caption).foregroundStyle(.secondary) }
                }

                Section {
                    Button("曲を削除", role: .destructive) {
                        library.delete(track)
                        dismiss()
                    }
                }
            }
            .navigationTitle("曲を編集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save(); dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func save() {
        library.update(track)
        if let name = track.fileName {
            let url = library.documentsURL.appendingPathComponent(name)
            let art = track.artworkFileName.flatMap {
                try? Data(contentsOf: library.artworkDirectory.appendingPathComponent($0))
            }
            try? TagWriter.writeMP3Tags(to: url, track: track, artworkData: art)
            TagWriter.writeLRC(for: track, beside: url)
        }
        if player.current?.id == track.id { player.current = track }
    }

    private func searchCandidates() async {
        busy = true
        candidates = (try? await MetadataService.search(title: track.title, artist: track.artist)) ?? []
        status = candidates.isEmpty ? "候補が見つかりませんでした" : "候補 \(candidates.count)件"
        busy = false
    }

    private func applyCandidate(_ candidate: MetadataCandidate) async {
        track.title = candidate.title
        track.artist = candidate.artist
        track.album = candidate.album
        track.genre = candidate.genre
        track.year = candidate.year
        track.trackNumber = candidate.trackNumber
        if let url = candidate.artworkURL,
           let data = await MetadataService.downloadArtwork(url) {
            track.artworkFileName = library.saveArtwork(data, for: track.id)
        }
        status = "候補を適用しました"
    }

    private func refetchLyrics() async {
        busy = true
        let fetched = await LyricsService.fetch(title: track.title, artist: track.artist,
                                                album: track.album, duration: track.duration)
        if fetched.isEmpty {
            status = "歌詞が見つかりませんでした"
        } else {
            track.lyrics = fetched.synced
            track.plainLyrics = fetched.plain
            track.lyricOffset = 0
            status = "歌詞を取得しました（\(fetched.source)、\(fetched.synced.count)行）"
        }
        busy = false
    }

    private func downloadModels() async {
        modelProgress = 0
        do {
            try await aligner.downloadModels(progress: { p in
                Task { @MainActor in modelProgress = p }
            }, status: { message in
                Task { @MainActor in status = message }
            })
        } catch {
            status = error.localizedDescription
        }
        modelProgress = nil
    }

    private func runAlignment() async {
        guard let name = track.fileName else { return }
        busy = true
        alignProgress = 0
        do {
            let url = library.documentsURL.appendingPathComponent(name)
            track.lyrics = try await aligner.align(
                audioURL: url, lines: track.lyrics,
                progress: { p in Task { @MainActor in alignProgress = p } },
                status: { message in Task { @MainActor in status = message } })
            track.lyricOffset = 0
            save()   // 新しい同期歌詞を保存（タグ・LRC含む）
            if status.isEmpty || !status.contains("完了") { status = "アライメント完了" }
        } catch is CancellationError {
            status = "アライメントをキャンセルしました"
        } catch {
            status = error.localizedDescription
        }
        alignProgress = nil
        busy = false
    }
}
