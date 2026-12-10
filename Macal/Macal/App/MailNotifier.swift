import AppKit
import Foundation
import MacalKit
import UserNotifications

/// Posts a notification for new inbox mail while Macal runs, and opens the message when one
/// is clicked. Accounts can be muted in Settings › Accounts.
@MainActor
final class MailNotifier: NSObject, UNUserNotificationCenterDelegate {
    private weak var model: AppModel?
    private var task: Task<Void, Never>?
    /// Messages behind posted notifications, by `MessageSummary.id`, so a click can open them.
    private var posted: [String: MessageSummary] = [:]

    private static let mutedKey = "notifications.mutedAccounts"
    private static let messageKey = "message"

    init(model: AppModel) {
        self.model = model
    }

    func start(source: any NewMailSource) {
        guard task == nil else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        Task { _ = try? await center.requestAuthorization(options: [.alert, .sound]) }
        task = Task { [weak self] in
            for await messages in source.newMail() {
                await self?.notify(messages)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    // MARK: Muting

    static func isMuted(_ accountID: UUID) -> Bool {
        mutedAccounts.contains(accountID.uuidString)
    }

    static func setMuted(_ isMuted: Bool, for accountID: UUID) {
        var accounts = mutedAccounts
        if isMuted {
            accounts.insert(accountID.uuidString)
        } else {
            accounts.remove(accountID.uuidString)
        }
        UserDefaults.standard.set(accounts.sorted(), forKey: mutedKey)
    }

    private static var mutedAccounts: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: mutedKey) ?? [])
    }

    // MARK: Posting

    private func notify(_ messages: [MessageSummary]) async {
        guard let accountID = messages.first?.accountID, !Self.isMuted(accountID),
              let account = model?.account(withID: accountID)
        else { return }
        let center = UNUserNotificationCenter.current()
        for alert in NewMailAlert.alerts(for: messages, accountName: account.displayName) {
            let content = UNMutableNotificationContent()
            content.title = alert.title
            content.subtitle = alert.subtitle
            content.body = alert.body
            content.sound = .default
            content.threadIdentifier = alert.accountID.uuidString
            if let id = alert.messageID {
                content.userInfo = [Self.messageKey: id]
                posted[id] = messages.first { $0.id == id }
            }
            let request = UNNotificationRequest(
                identifier: alert.messageID ?? UUID().uuidString, content: content, trigger: nil)
            try? await center.add(request)
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    /// In front, the list already shows the mail: the notification only goes to Notification Center.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.list]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let id = response.notification.request.content.userInfo[Self.messageKey] as? String
        await open(messageID: id)
    }

    /// Brings Macal forward with the message selected, or the inbox for a count (or a
    /// message posted before Macal was last started).
    private func open(messageID: String?) {
        guard let model else { return }
        NSApp.activate()
        NSApp.windows.first { $0.identifier?.rawValue == "main" }?.makeKeyAndOrderFront(nil)
        if let messageID, let message = posted[messageID] {
            model.open(message)
        } else {
            model.selection = .inbox
        }
    }
}
