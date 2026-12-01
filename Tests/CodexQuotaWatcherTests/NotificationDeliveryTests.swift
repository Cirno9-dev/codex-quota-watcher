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
    let first = delivery.submit(request, onSuccess: { accepted += 1 })
    delivery.submit(request, onSuccess: { accepted += 1 })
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
    await delivery.submit(request, onSuccess: { Issue.record("System did not accept this request") }).value
    #expect(attempts == (denied ? 1 : 3))
    #expect(failures == 1)
}
