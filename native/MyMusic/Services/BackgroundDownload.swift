import Foundation
import UIKit
import UserNotifications

/// バックグラウンドURLSessionダウンロード。
/// アプリを離れても（サスペンドされても）ダウンロードが続き、
/// 完了時にアプリが起こされて続きの処理（候補検索・歌詞取得）が走る。
final class BackgroundDownloader: NSObject, URLSessionDownloadDelegate {
    static let shared = BackgroundDownloader()
    /// AppDelegateの handleEventsForBackgroundURLSession から渡される完了ハンドラ
    static var backgroundCompletionHandler: (() -> Void)?

    private let lock = NSLock()
    private var continuations: [Int: CheckedContinuation<URL, Error>] = [:]
    private var destinations: [Int: URL] = [:]
    private var progressHandlers: [Int: (Double) -> Void] = [:]
    private var finished: Set<Int> = []

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(
            withIdentifier: "com.noradesu.mymusic.background-download")
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = true
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 3600
        config.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    /// ダウンロードして destination に配置して返す。進捗は0...1
    func download(from remote: URL, to destination: URL,
                  userAgent: String? = nil,
                  progress: @escaping (Double) -> Void) async throws -> URL {
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        return try await withCheckedThrowingContinuation { continuation in
            var request = URLRequest(url: remote)
            // 重要：Range無しの単発GETはgooglevideo側で強く絞られる
            // （2026-12実測 3.4MBで108秒 → Range付き4.2秒）。
            // bytes=0- を付けるだけで通常速度になる。
            request.setValue("bytes=0-", forHTTPHeaderField: "Range")
            if let userAgent {
                request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            }
            let task = session.downloadTask(with: request)
            lock.lock()
            continuations[task.taskIdentifier] = continuation
            destinations[task.taskIdentifier] = destination
            progressHandlers[task.taskIdentifier] = progress
            lock.unlock()
            task.resume()
        }
    }

    private func takeContinuation(_ id: Int) -> CheckedContinuation<URL, Error>? {
        lock.lock()
        defer { lock.unlock() }
        progressHandlers[id] = nil
        destinations[id] = nil
        return continuations.removeValue(forKey: id)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        lock.lock()
        let handler = progressHandlers[downloadTask.taskIdentifier]
        lock.unlock()
        handler?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let id = downloadTask.taskIdentifier
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 && http.statusCode != 206 {
            takeContinuation(id)?.resume(throwing: NSError(
                domain: "MyMusic", code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "ダウンロードに失敗しました（HTTP \(http.statusCode)）"]))
            return
        }
        lock.lock()
        let destination = destinations[id]
        lock.unlock()
        guard let destination else { return }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            lock.lock()
            finished.insert(id)
            lock.unlock()
            takeContinuation(id)?.resume(returning: destination)
        } catch {
            takeContinuation(id)?.resume(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        let id = task.taskIdentifier
        lock.lock()
        let wasFinished = finished.remove(id) != nil
        lock.unlock()
        guard !wasFinished else { return }
        if let error {
            takeContinuation(id)?.resume(throwing: error)
        } else if continuations[id] != nil {
            takeContinuation(id)?.resume(throwing: NSError(
                domain: "MyMusic", code: 4,
                userInfo: [NSLocalizedDescriptionKey: "ダウンロードが完了しませんでした"]))
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            Self.backgroundCompletionHandler?()
            Self.backgroundCompletionHandler = nil
        }
    }
}

/// ローカル通知（候補選択の準備完了をお知らせ）
enum ImportNotifications {
    static func requestPermission() {
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    static func notifyDownloadReady(title: String) {
        let content = UNMutableNotificationContent()
        content.title = "ダウンロードできました"
        content.body = title.isEmpty
            ? "候補を選んでライブラリに追加してね"
            : "「\(title)」の候補を選んでね"
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "mymusic-import-ready",
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 0.5, repeats: false))
        UNUserNotificationCenter.current().add(request)
    }
}

/// バックグラウンドダウンロード完了イベントと通知表示のためのAppDelegate
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        BackgroundDownloader.backgroundCompletionHandler = completionHandler
        // セッションを再生成してイベントを受け取る
        _ = BackgroundDownloader.shared
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
