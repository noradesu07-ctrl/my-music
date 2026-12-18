import Foundation
import Security
import SwiftUI
import UIKit
import WebKit

/// Spotifyアカウント連携。
/// アプリ内WebViewでログインし、sp_dc cookieをKeychainに保存して、
/// 検索ランキングのパーソナライズと、本人が選んだプレイリストの
/// MyMusicへの取り込み（2026-12-18に本人が希望）に使う。
/// 曲の自動追加・Spotify側への書き込みは一切しない
/// （読み取り専用クエリのみ。mutation系operationNameはコードに書かない）。
/// 取り込みはユーザーの明示操作でのみ行う。
/// sp_dcの値はログ・バックアップ・画面表示に出さない。

// MARK: - 資格情報ストア（Keychain）

enum SpotifyCredentialStore {
    struct Credential: Codable {
        var spDc: String
        var spT: String?
    }

    private static let account = "spotify-sp-dc"

    static func load() -> Credential? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(Credential.self, from: data)
    }

    static func save(_ credential: Credential) {
        guard let data = try? JSONEncoder().encode(credential) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(attributes as CFDictionary, nil)
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - 連携状態

@MainActor
final class SpotifyAccountService: ObservableObject {
    static let shared = SpotifyAccountService()

    @Published private(set) var linked = false
    @Published private(set) var needsRelogin = false
    @Published var statusText = ""

    private var expiryObserver: NSObjectProtocol?

    private init() {
        linked = SpotifyCredentialStore.load() != nil
        expiryObserver = NotificationCenter.default.addObserver(
            forName: SpotifySearchService.credentialExpiredNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.needsRelogin = true }
        }
    }

    /// ログイン画面で取得したcookieを検証し、本人のものと確認できたら保存する。
    func completeLogin(spDc: String, spT: String?) async -> Bool {
        let ok = await SpotifySearchService.verifyCredential(spDc: spDc, spT: spT)
        guard ok else { return false }
        SpotifyCredentialStore.save(.init(spDc: spDc, spT: spT))
        linked = true
        needsRelogin = false
        statusText = ""
        SpotifySearchService.invalidateCaches()
        return true
    }

    func logout() {
        SpotifyCredentialStore.delete()
        linked = false
        needsRelogin = false
        statusText = ""
        SpotifySearchService.invalidateCaches()
        // WebView側のspotify.com cookieも消して、次回ログインを素の状態からにする
        let store = WKWebsiteDataStore.default()
        store.httpCookieStore.getAllCookies { cookies in
            for cookie in cookies where cookie.domain.contains("spotify.com") {
                store.httpCookieStore.delete(cookie)
            }
        }
    }
}

// MARK: - ログイン画面

struct SpotifyLoginView: View {
    @ObservedObject private var service = SpotifyAccountService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var status = "Spotifyにログインしてね"
    @State private var finishing = false
    @State private var checkTrigger = 0
    @State private var lastTriedSpDc: String? = nil

    var body: some View {
        NavigationStack {
            ZStack {
                SpotifyWebView(checkTrigger: checkTrigger) { spDc, spT in
                    handle(spDc: spDc, spT: spT)
                }
                if finishing {
                    VStack(spacing: 12) {
                        ProgressView().tint(.white)
                        Text(status).foregroundStyle(.white)
                            .font(.system(size: 14))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black.opacity(0.85))
                }
            }
            .background(Color.black)
            .navigationTitle("Spotify連携")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完了") { checkTrigger += 1 }
                }
            }
        }
    }

    private func handle(spDc: String, spT: String?) {
        // 同じcookieでの再試行ループを避ける。値が変わったら再検証する
        guard !finishing, spDc != lastTriedSpDc else { return }
        lastTriedSpDc = spDc
        finishing = true
        status = "連携を確認中…"
        Task {
            if await service.completeLogin(spDc: spDc, spT: spT) {
                dismiss()
            } else {
                status = "まだログインが完了していないみたい。ログイン後に右上の「完了」を押してね"
                finishing = false
            }
        }
    }
}

private struct SpotifyWebView: UIViewRepresentable {
    let checkTrigger: Int
    let onCredential: (String, String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCredential: onCredential) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        // デフォルトUAだとログインを拒否される実績があるためMobile Safariに寄せる
        webView.customUserAgent =
            "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
        webView.navigationDelegate = context.coordinator
        context.coordinator.attach(to: webView)
        if let url = URL(string: "https://accounts.spotify.com/") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastCheckTrigger != checkTrigger {
            context.coordinator.lastCheckTrigger = checkTrigger
            context.coordinator.checkCookies()
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKHTTPCookieStoreObserver {
        let onCredential: (String, String?) -> Void
        var lastCheckTrigger = 0
        private weak var webView: WKWebView?

        init(onCredential: @escaping (String, String?) -> Void) {
            self.onCredential = onCredential
        }

        func attach(to webView: WKWebView) {
            self.webView = webView
            webView.configuration.websiteDataStore.httpCookieStore.add(self)
        }

        func detach() {
            webView?.configuration.websiteDataStore.httpCookieStore.remove(self)
        }

        // 完了検知の主判定：cookieの変化のたびにsp_dcの有無を見る
        func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
            checkCookies()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            checkCookies()
        }

        func checkCookies() {
            guard let store = webView?.configuration.websiteDataStore.httpCookieStore
            else { return }
            store.getAllCookies { [weak self] cookies in
                guard let self else { return }
                let spotify = cookies.filter { $0.domain.contains("spotify.com") }
                guard let spDc = spotify.first(where: { $0.name == "sp_dc" })?.value,
                      !spDc.isEmpty else { return }
                let spT = spotify.first(where: { $0.name == "sp_t" })?.value
                DispatchQueue.main.async { self.onCredential(spDc, spT) }
            }
        }
    }
}

// MARK: - 設定カード

struct SpotifySettingsCard: View {
    @ObservedObject private var service = SpotifyAccountService.shared
    @State private var showLogin = false
    @State private var showImport = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Spotify連携")
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                Spacer()
                Text(service.linked
                     ? (service.needsRelogin ? "再ログインが必要" : "連携中")
                     : "未連携")
                    .font(.system(size: 13))
                    .foregroundStyle(service.linked && !service.needsRelogin
                                     ? Theme.green
                                     : (service.needsRelogin ? .orange : Theme.sub))
            }
            Text("ログインすると検索の並びが自分のSpotifyの学習に合うようになるよ。自分のプレイリストを選ぶと、曲をYouTube MusicからダウンロードしてMyMusicに取り込める（ジャケットや曲名はSpotifyのまま）。見つからない曲は一覧でお知らせするよ。曲の自動追加はしません。Spotify側に書き込みもしません。")
                .font(.system(size: 13)).foregroundStyle(Theme.sub)
            HStack(spacing: 10) {
                Button {
                    showLogin = true
                } label: {
                    Text(service.linked ? "再ログインする" : "ログインして連携")
                        .font(.system(size: 15, weight: .bold))
                        .frame(maxWidth: .infinity).frame(height: 44)
                        .background(Theme.green).foregroundStyle(.black)
                        .clipShape(Capsule())
                }
                if service.linked {
                    Button {
                        service.logout()
                    } label: {
                        Text("解除")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 80, height: 44)
                            .background(Theme.card).foregroundStyle(.white)
                            .clipShape(Capsule())
                    }
                }
            }
            Button {
                showImport = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "square.and.arrow.down")
                    Text("Spotifyのプレイリストを取り込む")
                        .font(.system(size: 15, weight: .semibold))
                }
                .frame(maxWidth: .infinity).frame(height: 44)
                .background(Theme.card).foregroundStyle(.white)
                .overlay(Capsule().stroke(Theme.green, lineWidth: 1))
                .clipShape(Capsule())
            }
            if !service.statusText.isEmpty {
                Text(service.statusText)
                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
            }
        }
        .padding(16)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .sheet(isPresented: $showLogin) { SpotifyLoginView() }
        .sheet(isPresented: $showImport) { SpotifyPlaylistImportView() }
    }
}

// MARK: - プレイリスト取り込み画面

struct SpotifyPlaylistImportView: View {
    @EnvironmentObject var library: LibraryStore
    @ObservedObject private var service = SpotifyAccountService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var playlists: [SpotifySearchService.SPlaylist] = []
    @State private var loading = true
    @State private var errorText = ""
    @State private var showLogin = false
    @State private var importingURI: String? = nil
    @State private var progressText = ""
    @State private var doneText = ""
    @State private var duplicateTarget: SpotifySearchService.SPlaylist? = nil
    @State private var importTask: Task<Void, Never>? = nil
    @State private var importResult: ImportResult? = nil

    /// 取り込み結果（見つからなかった曲の一覧表示用）
    struct ImportResult: Identifiable {
        let id = UUID()
        let playlistName: String
        let downloadedCount: Int
        let reusedCount: Int
        let notFound: [SpotifySearchService.STrack]
        let failed: [(track: SpotifySearchService.STrack, reason: String)]
        let cancelled: Bool
    }

    var body: some View {
        NavigationStack {
            Group {
                if !service.linked {
                    VStack(spacing: 14) {
                        Image(systemName: "music.note.list")
                            .font(.system(size: 40)).foregroundStyle(Theme.sub)
                        Text("Spotifyに連携すると、自分のプレイリストを取り込めるよ")
                            .font(.system(size: 15)).foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                        Button {
                            showLogin = true
                        } label: {
                            Text("ログインして連携")
                                .font(.system(size: 15, weight: .bold))
                                .frame(maxWidth: .infinity).frame(height: 44)
                                .background(Theme.green).foregroundStyle(.black)
                                .clipShape(Capsule())
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if loading {
                    VStack(spacing: 12) {
                        ProgressView().tint(.white)
                        Text("プレイリストを取得中…")
                            .font(.system(size: 14)).foregroundStyle(Theme.sub)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !errorText.isEmpty {
                    VStack(spacing: 14) {
                        Text(errorText)
                            .font(.system(size: 15)).foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                        if service.needsRelogin {
                            Button {
                                showLogin = true
                            } label: {
                                Text("再ログインする")
                                    .font(.system(size: 15, weight: .bold))
                                    .frame(maxWidth: .infinity).frame(height: 44)
                                    .background(Theme.green).foregroundStyle(.black)
                                    .clipShape(Capsule())
                            }
                        }
                        Button("もう一度取得") { Task { await load() } }
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.green)
                            .frame(height: 44)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        if !doneText.isEmpty {
                            Text(doneText)
                                .font(.system(size: 14)).foregroundStyle(Theme.green)
                                .listRowBackground(Color.clear)
                        }
                        if playlists.isEmpty {
                            Text("プレイリストが見つからなかった")
                                .font(.system(size: 15)).foregroundStyle(Theme.sub)
                                .listRowBackground(Color.clear)
                        }
                        ForEach(playlists) { playlist in
                            row(playlist)
                                .listRowBackground(Color.clear)
                                .listRowSeparatorTint(Theme.hairline)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(ScreenBackground())
            .navigationTitle("Spotifyから取り込む")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
            .interactiveDismissDisabled(importingURI != nil)
            .sheet(isPresented: $showLogin, onDismiss: {
                if service.linked { Task { await load() } }
            }) { SpotifyLoginView() }
            .sheet(item: $importResult) { result in
                importResultView(result)
            }
            .confirmationDialog(
                "同じ名前のプレイリストがMyMusicにあるよ",
                isPresented: Binding(
                    get: { duplicateTarget != nil },
                    set: { if !$0 { duplicateTarget = nil } }),
                titleVisibility: .visible) {
                Button("中身を置き換える") {
                    if let target = duplicateTarget {
                        startImport(target, replaceExisting: true)
                    }
                    duplicateTarget = nil
                }
                Button("別名で追加する") {
                    if let target = duplicateTarget {
                        startImport(target, replaceExisting: false)
                    }
                    duplicateTarget = nil
                }
                Button("やめる", role: .cancel) { duplicateTarget = nil }
            }
            .task {
                if service.linked { await load() } else { loading = false }
            }
        }
    }

    private func row(_ playlist: SpotifySearchService.SPlaylist) -> some View {
        HStack(spacing: 12) {
            JacketView(track: artworkTrack(playlist), size: 52, radius: 6)
            VStack(alignment: .leading, spacing: 3) {
                Text(playlist.name)
                    .font(.system(size: 15, weight: .medium)).foregroundStyle(.white)
                    .lineLimit(1)
                Text(subtitle(playlist))
                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
                    .lineLimit(1)
            }
            Spacer()
            if importingURI == playlist.uri {
                VStack(alignment: .trailing, spacing: 4) {
                    HStack(spacing: 10) {
                        ProgressView().tint(Theme.green)
                        Button("キャンセル") { importTask?.cancel() }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.red)
                            .buttonStyle(.borderless)
                            .frame(minHeight: 36)
                    }
                    if !progressText.isEmpty {
                        Text(progressText)
                            .font(.system(size: 12)).foregroundStyle(Theme.sub)
                            .multilineTextAlignment(.trailing)
                    }
                }
            } else {
                Button {
                    if library.playlists.contains(where: { $0.name == playlist.name }) {
                        duplicateTarget = playlist
                    } else {
                        startImport(playlist, replaceExisting: false)
                    }
                } label: {
                    Text("取り込む")
                        .font(.system(size: 14, weight: .bold))
                        .padding(.horizontal, 16).frame(height: 36)
                        .background(Theme.green).foregroundStyle(.black)
                        .clipShape(Capsule())
                }
                .buttonStyle(.borderless)
                .disabled(importingURI != nil)
            }
        }
        .frame(minHeight: 64)
    }

    private func subtitle(_ playlist: SpotifySearchService.SPlaylist) -> String {
        var parts: [String] = []
        if let count = playlist.trackCount { parts.append("\(count)曲") }
        if !playlist.ownerName.isEmpty { parts.append(playlist.ownerName) }
        return parts.isEmpty ? "Spotify" : parts.joined(separator: " ・ ")
    }

    private func artworkTrack(_ playlist: SpotifySearchService.SPlaylist) -> Track {
        var track = Track(title: playlist.name, artist: playlist.ownerName)
        track.artworkURLString = playlist.artworkURLString
        return track
    }

    private func load() async {
        loading = true
        errorText = ""
        switch await SpotifySearchService.fetchMyPlaylists() {
        case .success(let fetched):
            playlists = fetched
            loading = false
            // 曲数は後から埋める（一覧表示を止めない）
            for playlist in fetched {
                if let count = await SpotifySearchService.playlistTrackCount(uri: playlist.uri),
                   let i = playlists.firstIndex(where: { $0.uri == playlist.uri }) {
                    playlists[i].trackCount = count
                }
            }
        case .failure(let error):
            playlists = []
            loading = false
            errorText = error.message
        }
    }

    private func startImport(_ playlist: SpotifySearchService.SPlaylist,
                             replaceExisting: Bool) {
        importTask = Task {
            await importPlaylist(playlist, replaceExisting: replaceExisting)
        }
    }

    /// 取り込み本体：曲一覧取得→1曲ずつYTMで特定して実際にダウンロード。
    /// ジャケット・曲名・アーティスト・アルバムはSpotifyのものをそのまま使う。
    /// YTMで見つからない曲はプレイリストに入れず、完了後に一覧で知らせる。
    /// 既にダウンロード済みの曲は再ダウンロードしない。
    /// キャンセル時はそこまでにダウンロードできた曲でプレイリストを作る。
    private func importPlaylist(_ playlist: SpotifySearchService.SPlaylist,
                                replaceExisting: Bool) async {
        importingURI = playlist.uri
        doneText = ""
        progressText = "曲を取得中…"
        defer { importingURI = nil; progressText = ""; importTask = nil }
        let spotifyTracks: [SpotifySearchService.STrack]
        switch await SpotifySearchService.fetchPlaylistTracks(uri: playlist.uri) {
        case .success(let fetched): spotifyTracks = fetched
        case .failure(let error):
            errorText = error.message
            return
        }
        guard !spotifyTracks.isEmpty else {
            doneText = "「\(playlist.name)」には取り込める曲がなかった"
            return
        }
        var collected: [Track] = []
        var notFound: [SpotifySearchService.STrack] = []
        var failed: [(track: SpotifySearchService.STrack, reason: String)] = []
        var downloadedCount = 0
        var reusedCount = 0
        var cancelled = false
        for (index, sp) in spotifyTracks.enumerated() {
            if Task.isCancelled { cancelled = true; break }
            progressText = "ダウンロード中 \(index + 1)/\(spotifyTracks.count)「\(sp.title)」"
            switch await downloadTrack(sp) {
            case .downloaded(let track):
                collected.append(track); downloadedCount += 1
            case .reused(let track):
                collected.append(track); reusedCount += 1
            case .notFound:
                notFound.append(sp)
            case .failed(let reason):
                failed.append((sp, reason))
            }
        }
        let name = replaceExisting ? playlist.name : uniqueName(playlist.name)
        if !collected.isEmpty {
            // ダウンロード済み0曲の時は既存プレイリストを消さない
            library.importPlaylist(name: name, tracks: collected,
                                   replaceExisting: replaceExisting)
        }
        doneText = "「\(name)」に\(collected.count)曲入れたよ"
            + (cancelled ? "（キャンセルしたので途中まで）" : "")
        if !notFound.isEmpty || !failed.isEmpty || cancelled {
            importResult = ImportResult(
                playlistName: name, downloadedCount: downloadedCount,
                reusedCount: reusedCount, notFound: notFound,
                failed: failed, cancelled: cancelled)
        }
    }

    private enum DownloadOutcome {
        case downloaded(Track)
        case reused(Track)
        case notFound
        case failed(String)
    }

    /// 1曲をYTMからダウンロードしてライブラリへ登録する。
    /// メタデータとジャケットはSpotifyのものを使う（YTM表記で上書きしない）。
    private func downloadTrack(_ sp: SpotifySearchService.STrack) async -> DownloadOutcome {
        let existing = existingTrack(for: sp)
        // 既にダウンロード済みなら再ダウンロードせず、表示情報だけSpotifyに合わせる
        if let existing, let fileName = existing.fileName,
           FileManager.default.fileExists(
               atPath: library.documentsURL.appendingPathComponent(fileName).path) {
            var track = existing
            applySpotifyMetadata(sp, to: &track)
            await saveSpotifyArtwork(sp, to: &track)
            library.update(track)
            return .reused(track)
        }
        // 音源特定：既存曲にvideoIDがあればそれを使い、無ければYTM検索でbestMatch
        var videoID = existing?.streamVideoID
        if videoID == nil {
            guard let songs = try? await YouTubeMusicService.searchSongs(
                      query: "\(sp.title) \(sp.artist)"),
                  let song = UnifiedSearch.bestMatch(
                      in: songs, title: sp.title, artist: sp.artist,
                      duration: sp.duration,
                      fields: { ($0.title, $0.artist, $0.duration) })
            else { return .notFound }
            videoID = song.videoID
        }
        guard let videoID else { return .notFound }
        if Task.isCancelled { return .failed("キャンセル") }
        // 歌詞はYTM公式を並行取得（取れなくても取り込みは続ける）
        async let lyricsTask = YouTubeMusicService.fetchLyrics(videoID: videoID)
        let downloaded: (url: URL, qualityLabel: String, loudnessLUFS: Double?)
        do {
            downloaded = try await YouTubeService.downloadAudio(videoID: videoID) { _ in }
        } catch {
            return .failed(error.localizedDescription)
        }
        var track = existing ?? Track(title: sp.title, artist: sp.artist)
        applySpotifyMetadata(sp, to: &track)
        track.streamVideoID = videoID
        track.sourceURL = "https://www.youtube.com/watch?v=\(videoID)"
        if let loudness = downloaded.loudnessLUFS { track.loudnessLUFS = loudness }
        if track.lyrics.isEmpty, let lyrics = await lyricsTask, !lyrics.isEmpty {
            track.lyrics = lyrics.synced
            track.plainLyrics = lyrics.plain
        }
        // Documentsへ配置（同名ファイルが別曲のものなら連番を付ける）
        let ext = downloaded.url.pathExtension.isEmpty
            ? "m4a" : downloaded.url.pathExtension
        let safeName = "\(sp.artist) - \(sp.title)"
            .replacingOccurrences(of: "/", with: "_")
        var dest = library.documentsURL.appendingPathComponent(safeName + "." + ext)
        var suffix = 2
        while FileManager.default.fileExists(atPath: dest.path),
              library.tracks.contains(where: {
                  $0.fileName == dest.lastPathComponent && $0.id != track.id }) {
            dest = library.documentsURL
                .appendingPathComponent("\(safeName) (\(suffix))." + ext)
            suffix += 1
        }
        do {
            if dest.standardizedFileURL != downloaded.url.standardizedFileURL {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.copyItem(at: downloaded.url, to: dest)
            }
        } catch {
            return .failed("保存に失敗しました：\(error.localizedDescription)")
        }
        track.fileName = dest.lastPathComponent
        await saveSpotifyArtwork(sp, to: &track)
        let artworkData = track.artworkFileName.flatMap {
            try? Data(contentsOf: library.artworkDirectory.appendingPathComponent($0))
        }
        try? TagWriter.writeMP3Tags(to: dest, track: track, artworkData: artworkData)
        TagWriter.writeLRC(for: track, beside: dest)
        if existing == nil {
            library.add(track)
        } else {
            library.update(track)
        }
        // 軽量化（設定ON時。既存の取り込みと同じ処理）
        if AudioCompressor.compressOnImport {
            _ = try? await AudioCompressor.compressTrack(track, library: library)
            if let updated = library.tracks.first(where: { $0.id == track.id }) {
                track = updated
            }
        }
        return .downloaded(track)
    }

    /// 曲名・アーティスト・アルバム・長さ・ジャケットURLはSpotifyのまま
    private func applySpotifyMetadata(_ sp: SpotifySearchService.STrack,
                                      to track: inout Track) {
        track.title = sp.title
        track.artist = sp.artist
        track.album = sp.album
        if sp.duration > 0 { track.duration = sp.duration }
        track.spotifyURI = sp.uri
        if let artwork = sp.artworkURLString { track.artworkURLString = artwork }
    }

    /// Spotifyのジャケット画像をダウンロードして保存する
    private func saveSpotifyArtwork(_ sp: SpotifySearchService.STrack,
                                    to track: inout Track) async {
        guard let urlString = sp.artworkURLString,
              let url = URL(string: urlString),
              let data = await MetadataService.downloadArtwork(url) else { return }
        track.artworkFileName = library.saveArtwork(data, for: track.id)
        if let image = UIImage(data: data) {
            track.hue = ArtworkColor.extract(image).hue
        }
    }

    private func existingTrack(for sp: SpotifySearchService.STrack) -> Track? {
        if let hit = library.tracks.first(where: { $0.spotifyURI == sp.uri }) {
            return hit
        }
        return library.tracks.first {
            UnifiedSearch.titleMatches($0.title, sp.title)
                && UnifiedSearch.artistMatches($0.artist, sp.artist)
                && ($0.duration <= 0 || sp.duration <= 0
                    || abs($0.duration - sp.duration) <= 6)
        }
    }

    private func uniqueName(_ name: String) -> String {
        guard library.playlists.contains(where: { $0.name == name }) else { return name }
        var n = 2
        while library.playlists.contains(where: { $0.name == "\(name) (\(n))" }) { n += 1 }
        return "\(name) (\(n))"
    }

    /// 取り込み結果：見つからなかった曲の一覧（スクロール可）
    private func importResultView(_ result: ImportResult) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("「\(result.playlistName)」の取り込み結果")
                        .font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                    Text("ダウンロード\(result.downloadedCount)曲"
                         + (result.reusedCount > 0
                            ? "・ダウンロード済み\(result.reusedCount)曲" : "")
                         + (result.cancelled ? "（キャンセルしたので途中まで）" : ""))
                        .font(.system(size: 14)).foregroundStyle(Theme.sub)
                    if !result.notFound.isEmpty {
                        Text("\(result.notFound.count)曲が見つかりませんでした。ファイルから追加してください")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.orange)
                        ForEach(result.notFound) { sp in
                            missingRow(sp)
                        }
                    }
                    if !result.failed.isEmpty {
                        Text("\(result.failed.count)曲はダウンロードに失敗しました。もう一度取り込むと再試行できます")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.orange)
                        ForEach(result.failed, id: \.track.uri) { item in
                            missingRow(item.track)
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(ScreenBackground())
            .navigationTitle("取り込み結果")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる") { importResult = nil }
                }
            }
        }
    }

    private func missingRow(_ sp: SpotifySearchService.STrack) -> some View {
        HStack(spacing: 12) {
            JacketView(track: {
                var t = Track(title: sp.title, artist: sp.artist)
                t.artworkURLString = sp.artworkURLString
                return t
            }(), size: 44, radius: 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(sp.title)
                    .font(.system(size: 15)).foregroundStyle(.white).lineLimit(1)
                Text(sp.artist)
                    .font(.system(size: 13)).foregroundStyle(Theme.sub).lineLimit(1)
            }
            Spacer()
        }
    }
}
