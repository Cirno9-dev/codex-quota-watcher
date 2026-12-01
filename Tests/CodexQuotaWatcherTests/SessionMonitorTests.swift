import Foundation
import Testing
import UserNotifications
@testable import CodexQuotaWatcher

@Test func notificationClickOpensTheOriginatingThreadEvenWhenNamesMatch() {
    for id in [UUID(), UUID()] {
        let thread = MonitoredThread(id: id.uuidString.lowercased(), name: "检查构建", updatedAt: 102,
                                     status: .init(type: "idle", activeFlags: nil))
        let notice = SessionNotice(id: UUID().uuidString, thread: thread, title: "Codex 本轮已完成")
        let content = notice.notificationContent
        let destination = content.sessionID(for: UNNotificationDefaultActionIdentifier)
        #expect(destination == id)
        #expect(content.sessionID(for: UNNotificationDismissActionIdentifier) == nil)
    }
    let missingThread = UNMutableNotificationContent()
    #expect(missingThread.sessionID(for: UNNotificationDefaultActionIdentifier) == nil)
    missingThread.threadIdentifier = "new?prompt=test"
    #expect(missingThread.sessionID(for: UNNotificationDefaultActionIdentifier) == nil)
}

private final class SessionFixture: SessionReading {
    var flags = ["waitingOnApproval"]
    var longRunningTitle: String? = "整理项目笔记"
    var hasNewTurn = false
    var longTurnStatus = "inProgress"
    var lookupFindsThread = true
    var failingMethod: String?
    var isLoaded = true
    var asyncQuestions: [[String: Any]] = []

    func request<T: Decodable>(_ method: String, params: [String: Any]) async throws -> T {
        if method == failingMethod, params["threadId"] as? String == "long-running" {
            throw SessionRPCError(method: method, code: -32601, message: "method not supported")
        }
        let rows: [[String: Any]]
        switch method {
        case "thread/loaded/list":
            return try decode(["data": isLoaded ? ["long-running"] : []])
        case "thread/list":
            if params["archived"] as? Bool == false && !lookupFindsThread {
                return try decode(["data": []])
            }
            if params["includedThreadIds"] != nil {
                rows = [["id": "long-running", "name": longRunningTitle as Any, "cwd": "/projects/one", "updatedAt": 1,
                         "status": ["type": "active", "activeFlags": flags]]]
            } else {
                rows = [["id": "quick", "name": "检查构建", "cwd": "/projects/two", "updatedAt": 102,
                         "status": ["type": "idle"]]]
            }
        case "thread/turns/list":
            #expect(params["itemsView"] as? String == "notLoaded")
            if params["threadId"] as? String == "quick" {
                rows = [
                    ["id": "second", "status": hasNewTurn ? "completed" : "inProgress", "completedAt": 104],
                    ["id": "first", "status": "completed", "completedAt": 101],
                    ["id": "cancelled", "status": "interrupted", "completedAt": 101],
                    ["id": "old", "status": "completed", "completedAt": 99]
                ]
            } else { rows = [["id": "open", "status": longTurnStatus]] }
        case "thread/items/list":
            rows = params["turnId"] as? String == "open" ? asyncQuestions : []
        default:
            Issue.record("Unexpected method \(method)")
            throw WatcherError.incompatible
        }
        return try decode(["data": rows])
    }

    private func decode<T: Decodable>(_ object: [String: Any]) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: object))
    }
}

@Test func asyncQuestionNotifiesOnceWhileThreadContinuesWorking() async throws {
    let fixture = SessionFixture()
    fixture.flags = []
    func entry(_ id: String, _ time: Int, questions: [[String: String]]) -> [String: Any] {
        ["item": ["id": id, "type": "agentMessage", "delivery": "async", "questions": questions],
         "completedAtMs": time * 1000]
    }
    fixture.asyncQuestions = [entry("info", 103, questions: []),
                              entry("prompt", 102, questions: [["title": "请选择"]]),
                              entry("old", 99, questions: [["title": "过期"]])]
    var notices: [SessionNotice] = []
    var monitor = SessionMonitor(start: Date(timeIntervalSince1970: 100)) { notices.append($0) }
    for time in [103, 106] {
        try await monitor.scan(fixture, at: Date(timeIntervalSince1970: Double(time)))
    }
    #expect(notices.filter { $0.title == "Codex 需要你回答" }.map(\.id) == ["long-running/question/prompt"])
}

@Test func monitorsConcurrentThreadsWithoutReplayingHistoryOrRepeatingAWait() async throws {
    let fixture = SessionFixture()
    var notices: [SessionNotice] = []
    func at(_ time: Double) -> Date { Date(timeIntervalSince1970: time) }
    var monitor = SessionMonitor(start: at(100)) { notices.append($0) }
    try await monitor.scan(fixture, at: at(102))
    try await monitor.scan(fixture, at: at(103))
    #expect(notices.map(\.title).sorted() == ["Codex 本轮已完成", "Codex 等待审批"].sorted())
    #expect(notices.contains { $0.id == "quick/first" && $0.thread.name == "检查构建" })
    #expect(notices.first { $0.thread.id == "quick" }?.notificationContent.body == "检查构建")
    #expect(notices.first { $0.thread.id == "long-running" }?.notificationContent.body == "整理项目笔记")

    fixture.flags = ["waitingOnUserInput"]
    fixture.longRunningTitle = nil
    fixture.hasNewTurn = true
    try await monitor.scan(fixture, at: at(104))
    try await monitor.scan(fixture, at: at(105))
    #expect(notices.count == 4)
    #expect(notices.contains { $0.id == "quick/second" })
    #expect(notices.contains { $0.title == "Codex 需要你回答" && $0.thread.id == "long-running" })
    #expect(notices.last { $0.thread.id == "long-running" }?.notificationContent.body == "")

    fixture.flags = []
    try await monitor.scan(fixture, at: at(106))
    fixture.flags = ["waitingOnUserInput"]
    try await monitor.scan(fixture, at: at(107))
    #expect(notices.count == 5)
    #expect(Set(notices.map(\.id)).count == 5)
}

@Test(arguments: ["thread/turns/list", "thread/items/list"])
func distinguishesMissingThreadFromHistoryInterfaceFailure(_ method: String) async throws {
    let fixture = SessionFixture()
    fixture.failingMethod = method
    var notices: [SessionNotice] = []
    var monitor = SessionMonitor(start: Date(timeIntervalSince1970: 100)) { notices.append($0) }
    func at(_ time: Double) -> Date { Date(timeIntervalSince1970: time) }
    let degraded = try await monitor.scan(fixture, at: at(105))
    #expect(degraded.issue?.contains(method) == true)
    #expect(degraded.issue?.contains("-32601") == true)
    #expect(degraded.pending.map(\.id) == ["long-running"])
    #expect(notices.contains { $0.id == "quick/first" })

    fixture.asyncQuestions = [["item": ["id": "prompt", "type": "agentMessage", "delivery": "async",
        "questions": [["title": "请选择"]]], "completedAtMs": 105_000]]
    _ = try await monitor.scan(fixture, at: at(180))
    fixture.failingMethod = nil
    let recovered = try await monitor.scan(fixture, at: at(200))
    #expect(recovered.issue == nil)
    #expect(notices.filter { $0.id == "long-running/question/prompt" }.count == 1)
    #expect(recovered.pending.first?.reasons == [.approval, .answer])

    fixture.failingMethod = method
    fixture.lookupFindsThread = false
    let archived = try await monitor.scan(fixture, at: at(201))
    #expect(archived.issue == nil)
    #expect(archived.pending.isEmpty)
}

@Test func pendingRowsFollowLiveWaitsRepliesAndTurnCompletion() async throws {
    let fixture = SessionFixture()
    fixture.flags = ["waitingOnUserInput", "waitingOnApproval"]
    var notices: [SessionNotice] = []
    var monitor = SessionMonitor(start: Date(timeIntervalSince1970: 100)) { notices.append($0) }
    func at(_ time: Double) -> Date { Date(timeIntervalSince1970: time) }
    let both = try await monitor.scan(fixture, at: at(101))
    #expect(both.pending.map(\.name) == ["整理项目笔记"])
    #expect(both.pending.first?.reasons == [.approval, .answer])

    fixture.flags = []
    fixture.longRunningTitle = nil
    let question: [String: Any] = ["item": ["id": "prompt", "type": "agentMessage", "delivery": "async",
        "questions": [["title": "请选择"]]], "completedAtMs": 90_000]
    fixture.asyncQuestions = [question]
    let pending = try await monitor.scan(fixture, at: at(102))
    #expect(pending.pending.first?.reasons == [.answer])
    #expect(pending.pending.first?.name == "未命名会话")
    #expect(!notices.contains { $0.id == "long-running/question/prompt" })

    fixture.asyncQuestions.insert(["item": ["id": "reply", "type": "userMessage"], "completedAtMs": 103_000], at: 0)
    let answered = try await monitor.scan(fixture, at: at(103))
    #expect(answered.pending.isEmpty)
    fixture.asyncQuestions = [question]
    _ = try await monitor.scan(fixture, at: at(104))
    fixture.longTurnStatus = "completed"
    let finished = try await monitor.scan(fixture, at: at(105))
    #expect(finished.pending.isEmpty)
}
