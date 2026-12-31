import AppKit
import UserNotifications

/// Posts system notifications for sessions that need the user, and reports clicks on them.
/// Permission is requested the first time there is something to post. When the user says no,
/// notifications are skipped quietly and everything else keeps working.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    /// A notification was clicked. Carries the session id.
    var onOpenSession: ((String) -> Void)?

    private let center = UNUserNotificationCenter.current()
    private var didLogRefusal = false
    private nonisolated static let sessionKey = "sessionId"

    /// The notification center needs an app bundle. A bare executable has none.
    static var isAvailable: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    override init() {
        super.init()
        center.delegate = self
    }

    func post(_ event: SessionEvent) {
        let title = NotificationText.title(for: event)
        let body = NotificationText.body(for: event)
        let identifier = NotificationText.identifier(forSession: event.sessionId)
        let sessionId = event.sessionId
        let projectId = event.projectId
        Task { @MainActor [weak self] in
            guard let self, await self.isAllowed() else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.threadIdentifier = projectId
            content.userInfo = [Notifier.sessionKey: sessionId]
            // One notification per session: a newer one replaces the older one.
            let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
            do {
                try await self.center.add(request)
            } catch {
                Log.error("A notification could not be posted")
            }
        }
    }

    /// Withdraws notifications for sessions that no longer need attention.
    func clear(sessionIds: [String]) {
        guard !sessionIds.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: sessionIds.map(NotificationText.identifier(forSession:)))
    }

    /// One log line with the current permission, so a missing notification can be explained.
    /// Reading the permission never asks the user anything.
    func logPermission() {
        Task { @MainActor in
            let text: String
            switch await Notifier.authorizationStatus() {
            case .authorized, .provisional: text = "allowed"
            case .notDetermined: text = "not asked yet"
            default: text = "turned off"
            }
            Log.info("Notifications: \(text)")
        }
    }

    private func isAllowed() async -> Bool {
        switch await Notifier.authorizationStatus() {
        case .authorized, .provisional:
            return true
        case .notDetermined:
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            if !granted { logRefusal() }
            return granted
        default:
            logRefusal()
            return false
        }
    }

    /// Outside the main actor on purpose: the system answers on a background queue, and a
    /// callback written inside main actor code is checked at run time to be on the main thread.
    private nonisolated static func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    private func logRefusal() {
        guard !didLogRefusal else { return }
        didLogRefusal = true
        Log.info("Notifications are turned off for \(ProductName.display), so none will be shown")
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// Show the banner even when Pod is the active app: this only happens while its window is hidden.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let sessionId = response.notification.request.content.userInfo[Notifier.sessionKey] as? String
        let isOpen = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        completionHandler()
        guard isOpen, let sessionId else { return }
        Task { @MainActor [weak self] in
            self?.onOpenSession?(sessionId)
        }
    }
}
