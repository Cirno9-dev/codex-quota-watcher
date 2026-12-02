import AppKit
import UserNotifications

extension SessionNotice {
    var notificationContent: UNNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = thread.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        content.threadIdentifier = thread.id
        content.sound = .default
        return content
    }
}

extension UNNotificationContent {
    func sessionID(for actionIdentifier: String) -> UUID? {
        guard actionIdentifier == UNNotificationDefaultActionIdentifier else { return nil }
        return UUID(uuidString: threadIdentifier)
    }
}

@MainActor
final class SessionNotifications: NSObject, UNUserNotificationCenterDelegate {
    let preferences = NotificationPreferences()
    private let center = UNUserNotificationCenter.current()
    private lazy var delivery = NotificationDelivery(preferences: preferences) { [center] in try await center.add($0) }
    private var monitor: Task<Void, Never>?
    private(set) var denied = false
    private(set) var permissionError = false
    private(set) var authorized = false
    private(set) var monitorIssue: String?
    private(set) var deliveryIssue: String?
    private(set) var hasScan = false
    private(set) var pendingSessions: [PendingSession] = []
    var authorizationGranted: (() -> Void)?
    var changed: (() -> Void)?

    override init() {
        super.init()
        // A click can launch the watcher. Register before NSApplication starts delivering events.
        center.delegate = self
        delivery.failed = { [weak self] request, error in
            guard let self else { return }
            let issue = "最近未送达 · " + request.content.title + "（" + error.localizedDescription + "）"
            if issue != self.deliveryIssue {
                self.deliveryIssue = issue
                self.changed?()
            }
        }
    }

    func start() {
        Task {
            if await center.notificationSettings().authorizationStatus == .notDetermined {
                do {
                    _ = try await center.requestAuthorization(options: [.alert, .sound])
                    permissionError = false
                } catch {
                    permissionError = true
                    NSLog("Requesting notification permission: %@", error.localizedDescription)
                }
                changed?()
            }
            await checkPermission()
        }
    }

    func checkPermission() async {
        let status = await center.notificationSettings().authorizationStatus
        let blocked = status == .denied
        if denied != blocked { denied = blocked; changed?() }
        let allowed = status == .authorized || status == .provisional
        let wasAuthorized = authorized
        authorized = allowed
        if allowed && permissionError { permissionError = false; changed?() }
        if allowed && !wasAuthorized { authorizationGranted?() }
        guard monitor == nil else { return }
        // The pending-session menu also works when the user has disabled notification banners.
        monitor = Task { [weak self] in
            var observer = SessionMonitor(defaults: .standard) { [weak self] event in
                self?.submit(UNNotificationRequest(identifier: event.id, content: event.notificationContent, trigger: nil), kind: event.kind)
            }
            await observer.run { [weak self] result, issue in
                self?.update(result, issue: issue)
            }
        }
    }

    private func update(_ result: SessionScan?, issue: String?) {
        let pending = result?.pending ?? pendingSessions
        guard pending != pendingSessions || issue != monitorIssue || (!hasScan && result != nil) else { return }
        if result != nil { hasScan = true }
        pendingSessions = pending
        monitorIssue = issue
        changed?()
    }

    func stop() {
        monitor?.cancel()
        delivery.cancel()
        monitor = nil
    }

    func submit(_ request: UNNotificationRequest, kind: NotificationKind, whileRelevant: @escaping () -> Bool = { true },
                onHandled: @escaping () -> Void = {}) {
        if authorized { delivery.submit(request, kind: kind, whileRelevant: whileRelevant, onHandled: onHandled) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse) async {
        guard let id = response.notification.request.content.sessionID(for: response.actionIdentifier) else { return }
        await TerminalNavigator.open(id)
    }
}
