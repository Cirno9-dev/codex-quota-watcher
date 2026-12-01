import UserNotifications

@MainActor
final class NotificationDelivery {
    private var pending: [String: Task<Void, Never>] = [:]
    private let delays: [UInt64]
    private let send: (UNNotificationRequest) async throws -> Void
    var failed: ((UNNotificationRequest, Error) -> Void)?

    init(delays: [UInt64] = [1_000_000_000, 4_000_000_000],
         send: @escaping (UNNotificationRequest) async throws -> Void) {
        self.delays = delays
        self.send = send
    }

    @discardableResult
    func submit(_ request: UNNotificationRequest, whileRelevant: @escaping () -> Bool = { true },
                onSuccess: @escaping () -> Void = {}) -> Task<Void, Never> {
        let id = request.identifier
        if let existing = pending[id] { return existing }
        let task = Task {
            defer { pending[id] = nil }
            for attempt in 0...delays.count {
                guard !Task.isCancelled, whileRelevant() else { return }
                do {
                    try await send(request)
                    onSuccess()
                    return
                } catch {
                    guard !Task.isCancelled, whileRelevant() else { return }
                    let failure = error as NSError
                    if attempt == delays.count || (failure.domain == UNErrorDomain &&
                        [UNError.Code.notificationsNotAllowed, .notificationInvalidNoDate, .notificationInvalidNoContent]
                            .contains(where: { $0.rawValue == failure.code })) {
                        // Permission denied or invalid scheduling/content cannot be fixed by retrying.
                        failed?(request, error)
                        return
                    }
                    do { try await Task.sleep(nanoseconds: delays[attempt]) }
                    catch { return }
                }
            }
        }
        pending[id] = task
        return task
    }

    func cancel() { pending.values.forEach { $0.cancel() } }
}
