import Foundation
import Testing
import UserNotifications
@testable import CodexQuotaWatcher

@MainActor
@Test func transientNotificationFailureRetriesTheSameEventOnceSuccessfully() async {
    let request = UNNotificationRequest(identifier: "thread/turn", content: UNMutableNotificationContent(), trigger: nil)
    var attempts: [String] = []
    var accepted = 0
    let delivery = NotificationDelivery(delays: [0, 0]) { request in
        attempts.append(request.identifier)
        if attempts.count == 1 { throw URLError(.timedOut) }
    }
    let first = delivery.submit(request, kind: .completed, onHandled: { accepted += 1 })
    delivery.submit(request, kind: .completed, onHandled: { accepted += 1 })
    await first.value
    #expect(attempts == ["thread/turn", "thread/turn"])
    #expect(accepted == 1)
}

@MainActor
@Test(arguments: [true, false])
func failedNotificationsStopAfterTheRetryLimitOrPermissionDenial(denied: Bool) async {
    var attempts = 0
    var failures = 0
    let delivery = NotificationDelivery(delays: [0, 0]) { _ in
        attempts += 1
        if denied { throw NSError(domain: UNErrorDomain, code: UNError.Code.notificationsNotAllowed.rawValue) }
        throw URLError(.timedOut)
    }
    delivery.failed = { _, _ in failures += 1 }
    let request = UNNotificationRequest(identifier: "notice", content: UNMutableNotificationContent(), trigger: nil)
    await delivery.submit(request, kind: .completed, onHandled: { Issue.record("System did not accept this request") }).value
    #expect(attempts == (denied ? 1 : 3))
    #expect(failures == 1)
}

@MainActor
@Test func notificationTypesPersistIndependentlyAndMuteRetries() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = NotificationPreferences(defaults: defaults)
    #expect(NotificationKind.allCases.allSatisfy(preferences.isEnabled))
    preferences.setEnabled(false, for: .lowQuota)
    let restored = NotificationPreferences(defaults: try #require(UserDefaults(suiteName: suite)))
    #expect(NotificationKind.allCases.filter { !restored.isEnabled($0) } == [.lowQuota])

    let request = UNNotificationRequest(identifier: "example", content: UNMutableNotificationContent(), trigger: nil)
    var attempts = 0
    var handled = 0
    let delivery = NotificationDelivery(preferences: restored, delays: [0]) { _ in
        attempts += 1
        if attempts == 1 {
            preferences.setEnabled(false, for: .failed)
            throw URLError(.timedOut)
        }
    }
    for kind in [NotificationKind.lowQuota, .failed, .quotaRecovery] {
        await delivery.submit(request, kind: kind, onHandled: { handled += 1 }).value
    }
    #expect(attempts == 2)
    #expect(handled == 3)
}
