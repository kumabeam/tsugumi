import AppKit
import UserNotifications
import os

/// macOS の通知を出す。通知をクリックしたときの動きもここで受ける。
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let startAction = "start-recording"
    private static let meetingCategory = "meeting-detected"
    private static let resumeAction = "resume-recording"
    private static let pausedCategory = "recording-paused"
    /// 一時停止の通知は1つだけ出す（新しいもので置き換え、再開・停止したら消す）
    private static let pausedIdentifier = "recording-paused"
    private static let folderKey = "folder"

    /// 「会議を検知」の通知がクリックされたとき
    var onStartRequested: (() -> Void)?
    /// 「一時停止中」の通知で再開が押されたとき
    var onResumeRequested: (() -> Void)?
    /// 文字起こし完了などの通知がクリックされたとき（会議フォルダが渡る）
    var onOpenSession: ((URL) -> Void)?

    /// .app として起動していないとき（開発中のコマンド実行など）は通知を使えない
    private let available = Bundle.main.bundleIdentifier != nil
    private var center: UNUserNotificationCenter? { available ? .current() : nil }
    private let log = Logger(subsystem: "io.github.kumabeam.tsugumi", category: "notify")

    func setUp() {
        guard let center else { return }
        center.delegate = self
        let start = UNNotificationAction(identifier: Self.startAction, title: "録音する", options: [])
        let resume = UNNotificationAction(identifier: Self.resumeAction, title: "再開", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.meetingCategory, actions: [start], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.pausedCategory, actions: [resume], intentIdentifiers: []),
        ])
        center.requestAuthorization(options: [.alert, .sound]) { [log] granted, error in
            log.notice("通知の許可: \(granted ? "あり" : "なし")\(error.map { " \($0.localizedDescription)" } ?? "", privacy: .public)")
        }
        center.getNotificationSettings { [log] settings in
            log.notice("通知の設定: 状態 \(settings.authorizationStatus.rawValue) 表示 \(settings.alertSetting.rawValue) 通知センター \(settings.notificationCenterSetting.rawValue)")
        }
    }

    func notify(title: String, body: String, openFolder: URL? = nil) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let openFolder { content.userInfo = [Self.folderKey: openFolder.path] }
        post(content)
    }

    func notifyMeetingDetected() {
        let content = UNMutableNotificationContent()
        content.title = "会議が始まったようです"
        content.body = "クリックすると録音を始めます。"
        content.categoryIdentifier = Self.meetingCategory
        post(content)
    }

    func notifyPaused(body: String, folder: URL) {
        let content = UNMutableNotificationContent()
        content.title = "録音を一時停止しています"
        content.body = body
        content.categoryIdentifier = Self.pausedCategory
        content.userInfo = [Self.folderKey: folder.path]
        post(content, identifier: Self.pausedIdentifier)
    }

    func removePausedNotice() {
        center?.removeDeliveredNotifications(withIdentifiers: [Self.pausedIdentifier])
    }

    private func post(_ content: UNMutableNotificationContent, identifier: String = UUID().uuidString) {
        center?.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil)) { [log] error in
            if let error { log.notice("通知を出せなかった: \(error.localizedDescription, privacy: .public)") }
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let content = response.notification.request.content
        let folder = content.userInfo[Self.folderKey] as? String
        let isMeeting = content.categoryIdentifier == Self.meetingCategory
        let action = response.actionIdentifier
        let dismissed = action == UNNotificationDismissActionIdentifier
        await MainActor.run {
            if action == Self.resumeAction {
                self.onResumeRequested?()
            } else if isMeeting {
                if !dismissed { self.onStartRequested?() }
            } else if let folder {
                self.onOpenSession?(URL(fileURLWithPath: folder))
            }
        }
    }
}
