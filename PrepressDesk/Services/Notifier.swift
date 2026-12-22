import Foundation
import UserNotifications

enum Notifier {
    private static let dailyID = "prepress.daily"
    private static let launchID = "prepress.launch"

    static func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
    }

    static func notifyLaunchSummary(incomplete: Int, highlights: String) {
        let content = UNMutableNotificationContent()
        content.title = "印前台"
        let trimmed = highlights.trimmingCharacters(in: .whitespacesAndNewlines)
        content.body = trimmed.isEmpty ? "还有 \(incomplete) 单未完成" : trimmed

        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [launchID])
        center.removePendingNotificationRequests(withIdentifiers: [launchID])
        center.add(UNNotificationRequest(identifier: launchID, content: content, trigger: nil)) { _ in }
    }

    static func rescheduleDaily(hour: Int, minute: Int, enabled: Bool, body: String) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [dailyID])
        let nothingPending = body.contains("还有 0 单")
        guard enabled, !nothingPending else { return }

        let content = UNMutableNotificationContent()
        content.title = "印前台"
        content.body = body

        var components = DateComponents()
        components.hour = min(23, max(0, hour))
        components.minute = min(59, max(0, minute))
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: true)
        center.add(UNNotificationRequest(identifier: dailyID, content: content, trigger: trigger)) { _ in }
    }
}
