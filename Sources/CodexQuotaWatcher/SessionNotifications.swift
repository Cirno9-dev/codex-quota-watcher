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
    private let center = UNUserNotificationCenter.current()
    private var monitor: Task<Void, Never>?
    private(set) var denied = false
    private(set) var permissionError = false
    private(set) var waitingForCodex = false
    var changed: (() -> Void)?

    override init() {
        super.init()
        // A click can launch the watcher. Register before NSApplication starts delivering events.
        center.delegate = self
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
        guard status == .authorized || status == .provisional else { stop(); return }
        if permissionError { permissionError = false; changed?() }
        guard monitor == nil else { return }
        monitor = Task { [weak self] in
            var observer = SessionMonitor { [weak self] event in
                Task { @MainActor in self?.deliver(event) }
            }
            await observer.run { [weak self] connected in
                Task { @MainActor in
                    let waiting = !connected
                    guard let self, self.waitingForCodex != waiting else { return }
                    self.waitingForCodex = waiting
                    self.changed?()
                }
            }
        }
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
    }

    private func deliver(_ notice: SessionNotice) {
        center.add(UNNotificationRequest(identifier: notice.id, content: notice.notificationContent, trigger: nil)) { error in
            if let error { NSLog("Session notification: %@", error.localizedDescription) }
        }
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
