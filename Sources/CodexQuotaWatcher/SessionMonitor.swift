import Foundation

struct MonitoredThread: Decodable {
    struct Status: Decodable {
        let type: String
        let activeFlags: [String]?
    }
    let id: String
    let name: String?
    let updatedAt: Int
    let status: Status
}

struct MonitoredTurn: Decodable {
    let id: String
    let status: String
    let completedAt: Int?
    let startedAt: Int?

    func endTime(previouslyActive: Bool, now: Int) -> Int? {
        if status == "failed", completedAt == nil {
            // A previously observed running turn has just failed. For a first sighting,
            // its start time can still establish that the failure is recent.
            return previouslyActive ? now : startedAt
        }
        return completedAt
    }
}

private struct SessionItemEntry: Decodable {
    struct Item: Decodable {
        struct Question: Decodable {}
        let id: String
        let type: String
        let delivery: String?
        let questions: [Question]?
    }
    let item: Item
    let startedAtMs: Int?
    let completedAtMs: Int?
    var isQuestion: Bool {
        item.type == "agentMessage" && item.delivery == "async" && item.questions?.isEmpty == false
    }
    var time: Int? { (completedAtMs ?? startedAtMs).map { $0 / 1000 } }
}

struct SessionNotice {
    let id: String
    let thread: MonitoredThread
    let kind: NotificationKind

    var title: String {
        switch kind {
        case .answer: return "Codex 需要你回答"
        case .completed: return "Codex 本轮已完成"
        default: return "Codex " + kind.label
        }
    }
}

enum WaitReason: String, CaseIterable {
    case approval = "waitingOnApproval"
    case answer = "waitingOnUserInput"

    var label: String { self == .approval ? "等待审批" : "等待回答" }
    var notificationKind: NotificationKind { self == .approval ? .approval : .answer }
}

struct PendingSession: Equatable {
    let id: String
    let name: String
    let reasons: [WaitReason]

    init?(_ thread: MonitoredThread, asyncQuestion: Bool) {
        let flags = thread.status.activeFlags ?? []
        reasons = WaitReason.allCases.filter { flags.contains($0.rawValue) || ($0 == .answer && asyncQuestion) }
        guard !reasons.isEmpty else { return nil }
        id = thread.id
        let title = thread.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        name = title.flatMap { $0.isEmpty ? nil : $0 } ?? "未命名会话"
    }
}

struct SessionScan {
    var pending: [PendingSession] = []
    var issue: String?
}

struct SessionEvents {
    let startedAt: Int
    private var observed: [String: Int] = [:]
    private var waiting: [String: Set<String>] = [:]

    init(startedAt: Int) { self.startedAt = startedAt }

    mutating func observe(_ thread: MonitoredThread) -> [SessionNotice] {
        let flags = Set(thread.status.activeFlags ?? [])
        let new = flags.subtracting(waiting[thread.id] ?? [])
        waiting[thread.id] = flags.isEmpty ? nil : flags
        return new.sorted().compactMap { flag in
            guard let reason = WaitReason(rawValue: flag) else { return nil }
            return SessionNotice(id: UUID().uuidString, thread: thread, kind: reason.notificationKind)
        }
    }

    mutating func observe(_ turn: MonitoredTurn, in thread: MonitoredThread, endTime: Int?, since: Int) -> SessionNotice? {
        guard let time = endTime, time >= max(startedAt, since) else { return nil }
        let kind: NotificationKind
        switch turn.status {
        case "completed": kind = .completed
        case "failed": kind = .failed
        default: return nil
        }
        let key = "\(thread.id)/\(turn.id)"
        guard observed.updateValue(time, forKey: key) == nil else { return nil }
        return SessionNotice(id: key, thread: thread, kind: kind)
    }

    fileprivate mutating func observe(_ entry: SessionItemEntry, in thread: MonitoredThread, since: Int) -> SessionNotice? {
        let item = entry.item
        guard entry.isQuestion,
              let time = entry.time, time >= max(startedAt, since) else { return nil }
        let key = "\(thread.id)/question/\(item.id)"
        guard observed.updateValue(time, forKey: key) == nil else { return nil }
        return SessionNotice(id: key, thread: thread, kind: .answer)
    }

    mutating func prune(before cutoff: Int, retrySince: [String: Int], waitingIDs: Set<String>) {
        observed = observed.filter { key, time in
            if time >= cutoff { return true }
            guard let slash = key.firstIndex(of: "/"), let since = retrySince[String(key[..<slash])] else { return false }
            return time >= since
        }
        waiting = waiting.filter { waitingIDs.contains($0.key) }
    }
}

private struct Page<Item: Decodable>: Decodable {
    let data: [Item]
    let nextCursor: String?
}

protocol SessionReading {
    func request<T: Decodable>(_ method: String, params: [String: Any]) async throws -> T
}

struct SessionMonitor {
    static var socketPath: String {
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        return home.appendingPathComponent("app-server-control/app-server-control.sock").path
    }
    private var events: SessionEvents
    private var lastScan: Int
    private var retrySince: [String: Int] = [:]
    private var activeQuestions: [String: [String: Bool]] = [:]
    private let notify: (SessionNotice) async -> Void

    init(start: Date = Date(), notify: @escaping (SessionNotice) async -> Void) {
        // Codex timestamps have one-second precision. Skip turns from before launch.
        lastScan = Int(start.timeIntervalSince1970.rounded(.up))
        events = SessionEvents(startedAt: lastScan)
        self.notify = notify
    }

    mutating func run(update: (SessionScan?, String?) async -> Void) async {
        while !Task.isCancelled {
            do {
                let socket = try await SessionSocket.connect(path: Self.socketPath)
                defer { socket.close() }
                while !Task.isCancelled {
                    let result = try await scan(socket)
                    try Task.checkCancellation()
                    await update(result, result.issue)
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                }
            } catch {
                if Task.isCancelled { return }
                let issue: String
                if let error = error as? SessionRPCError { issue = error.summary }
                else if error is DecodingError || error as? WatcherError == .incompatible { issue = "Codex 会话接口返回了不兼容的数据" }
                else { issue = "等待重新连接 Codex" }
                await update(nil, issue)
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    @discardableResult
    mutating func scan(_ socket: some SessionReading, at date: Date = Date()) async throws -> SessionScan {
        let now = Int(date.timeIntervalSince1970)
        // Overlap scans so a just-completed turn has time to appear in local history.
        let cutoff = max(events.startedAt, lastScan - 10)
        var threads: [String: MonitoredThread] = [:]
        let sources = ["cli", "vscode", "appServer", "exec"]
        let filters: [String: Any] = ["sourceKinds": sources, "useStateDbOnly": true, "limit": 100]
        var params = filters
        params["sortKey"] = "updated_at"
        repeat {
            let page: Page<MonitoredThread> = try await socket.request("thread/list", params: params)
            for thread in page.data where thread.updatedAt >= cutoff { threads[thread.id] = thread }
            params["cursor"] = page.nextCursor
            if page.data.last.map({ $0.updatedAt < cutoff }) == true { break }
        } while params["cursor"] != nil

        // A long-running thread may still need approval even if its history is old.
        var loaded: Set<String> = []
        var cursor: String?
        repeat {
            let args = cursor.map { ["cursor": $0] } ?? [:]
            let page: Page<String> = try await socket.request("thread/loaded/list", params: args)
            loaded.formUnion(page.data)
            cursor = page.nextCursor
        } while cursor != nil
        let missing = Array(loaded.union(retrySince.keys).subtracting(threads.keys))
        for start in stride(from: 0, to: missing.count, by: 100) {
            var args = filters
            args["includedThreadIds"] = Array(missing[start..<min(start + 100, missing.count)])
            let page: Page<MonitoredThread> = try await socket.request("thread/list", params: args)
            for thread in page.data { threads[thread.id] = thread }
        }

        var result = SessionScan()
        var nextQuestions: [String: [String: Bool]] = [:]
        retrySince = retrySince.filter { threads[$0.key] != nil }
        for thread in threads.values {
            let since = retrySince[thread.id] ?? cutoff
            let history = try await scanTurns(socket, thread: thread, since: since, now: now)
            if let error = history.error {
                // The history API has used the same RPC code for missing threads and unrelated errors.
                // Recheck membership before treating a failed history read as an archive/deletion race.
                var lookup = filters
                lookup["includedThreadIds"] = [thread.id]
                lookup["archived"] = false
                let check: Page<MonitoredThread> = try await socket.request("thread/list", params: lookup)
                guard check.data.contains(where: { $0.id == thread.id }) else {
                    retrySince[thread.id] = nil
                    continue
                }
                result.issue = error.summary
                retrySince[thread.id] = since
            } else { retrySince[thread.id] = nil }

            let questions = loaded.contains(thread.id) ? history.questions : [:]
            if !questions.isEmpty { nextQuestions[thread.id] = questions }
            for notice in events.observe(thread) { await notify(notice) }
            if let pending = PendingSession(thread, asyncQuestion: questions.values.contains(true)) {
                result.pending.append(pending)
            }
        }
        result.pending.sort { $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name }
        events.prune(before: cutoff, retrySince: retrySince, waitingIDs: Set(result.pending.map(\.id)))
        activeQuestions = nextQuestions
        lastScan = now
        return result
    }

    private mutating func scanTurns(_ socket: some SessionReading, thread: MonitoredThread, since cutoff: Int, now: Int)
        async throws -> (questions: [String: Bool], error: SessionRPCError?) {
        let previous = activeQuestions[thread.id] ?? [:]
        var questions: [String: Bool] = [:]
        var failure: SessionRPCError?
        var args: [String: Any] = ["threadId": thread.id, "limit": 16, "itemsView": "notLoaded"]
        repeat {
            let page: Page<MonitoredTurn>
            do { page = try await socket.request("thread/turns/list", params: args) }
            catch let error as SessionRPCError { return (previous.merging(questions) { _, new in new }, error) }
            for turn in page.data.reversed() {
                let active = turn.status == "inProgress"
                let endTime = turn.endTime(previouslyActive: previous[turn.id] != nil, now: now)
                guard active || (endTime ?? 0) >= cutoff else { continue }
                do {
                    let unresolved = try await scanQuestions(socket, thread: thread, turn: turn, since: cutoff,
                        needsHistory: active && previous[turn.id] == nil, previous: previous[turn.id] ?? false)
                    if active { questions[turn.id] = unresolved }
                } catch let error as SessionRPCError {
                    failure = error
                    if active { questions[turn.id] = previous[turn.id] }
                }
                if let notice = events.observe(turn, in: thread, endTime: endTime, since: cutoff) { await notify(notice) }
            }
            args["cursor"] = page.nextCursor
            if page.data.contains(where: { ($0.completedAt ?? cutoff) < cutoff }) { break }
        } while args["cursor"] != nil
        return (questions, failure)
    }

    private mutating func scanQuestions(_ socket: some SessionReading, thread: MonitoredThread,
        turn: MonitoredTurn, since cutoff: Int, needsHistory: Bool, previous: Bool) async throws -> Bool {
        var args: [String: Any] = ["threadId": thread.id, "turnId": turn.id, "sortDirection": "desc",
                                   "limit": 8, "deferOutput": [:] as [String: Any]]
        var unresolved: Bool?
        repeat {
            let page: Page<SessionItemEntry> = try await socket.request("thread/items/list", params: args)
            for entry in page.data where unresolved == nil {
                if entry.isQuestion { unresolved = true }
                else if entry.item.type == "userMessage" { unresolved = false }
            }
            for entry in page.data.reversed() {
                if let notice = events.observe(entry, in: thread, since: cutoff) { await notify(notice) }
            }
            args["cursor"] = page.nextCursor
            if (!needsHistory || unresolved != nil), page.data.last?.time.map({ $0 < cutoff }) == true { break }
        } while args["cursor"] != nil
        return unresolved ?? (args["cursor"] == nil ? false : previous)
    }
}
