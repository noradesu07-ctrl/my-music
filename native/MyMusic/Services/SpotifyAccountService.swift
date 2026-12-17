import Foundation
import Security
import SwiftUI
import WebKit

/// Spotifyアカウント連携（学習目的のみ）。
/// アプリ内WebViewでログインし、sp_dc cookieをKeychainに保存して、
/// 検索ランキングのパーソナライズだけに使う。
/// プレイリスト取り込み・曲の自動追加・Spotify側への書き込みは一切しない
/// （読み取り専用クエリのみ。mutation系operationNameはコードに書かない）。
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
            .navigationTitle("Spotify連携（学習のみ）")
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

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Spotify連携（学習のみ）")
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
            Text("ログインすると検索の並びが自分のSpotifyの学習に合うようになるよ。プレイリストは取り込みません。曲の自動追加もしません。Spotify側に書き込みもしません。")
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
            if !service.statusText.isEmpty {
                Text(service.statusText)
                    .font(.system(size: 13)).foregroundStyle(Theme.sub)
            }
        }
        .padding(16)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .sheet(isPresented: $showLogin) { SpotifyLoginView() }
    }
}
