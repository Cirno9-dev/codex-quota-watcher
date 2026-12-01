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
    var time: Int? { (completedAtMs ?? startedAtMs).map { $0 / 1000 } }
}

struct SessionNotice {
    let id: String
    let thread: MonitoredThread
    let title: String
}

struct SessionEvents {
    let startedAt: Int
    private var delivered: [String: Int] = [:]
    private var waiting: [String: Set<String>] = [:]

    init(startedAt: Int) { self.startedAt = startedAt }

    mutating func observe(_ thread: MonitoredThread) -> [SessionNotice] {
        let flags = Set(thread.status.activeFlags ?? [])
        let new = flags.subtracting(waiting[thread.id] ?? [])
        waiting[thread.id] = flags.isEmpty ? nil : flags
        return new.sorted().compactMap { flag in
            let title: String
            switch flag {
            case "waitingOnApproval": title = "Codex 等待审批"
            case "waitingOnUserInput": title = "Codex 需要你回答"
            default: return nil
            }
            return SessionNotice(id: UUID().uuidString, thread: thread, title: title)
        }
    }

    mutating func observe(_ turn: MonitoredTurn, in thread: MonitoredThread, since: Int) -> SessionNotice? {
        guard turn.status == "completed", let time = turn.completedAt, time >= max(startedAt, since) else { return nil }
        let key = "\(thread.id)/\(turn.id)"
        guard delivered.updateValue(time, forKey: key) == nil else { return nil }
        return SessionNotice(id: key, thread: thread, title: "Codex 本轮已完成")
    }

    fileprivate mutating func observe(_ entry: SessionItemEntry, in thread: MonitoredThread, since: Int) -> SessionNotice? {
        let item = entry.item
        guard item.type == "agentMessage", item.delivery == "async", item.questions?.isEmpty == false,
              let time = entry.time, time >= max(startedAt, since) else { return nil }
        let key = "\(thread.id)/question/\(item.id)"
        guard delivered.updateValue(time, forKey: key) == nil else { return nil }
        return SessionNotice(id: key, thread: thread, title: "Codex 需要你回答")
    }

    mutating func prune(before cutoff: Int, loaded: Set<String>) {
        delivered = delivered.filter { $0.value >= cutoff }
        waiting = waiting.filter { loaded.contains($0.key) }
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
    private let notify: (SessionNotice) -> Void

    init(start: Date = Date(), notify: @escaping (SessionNotice) -> Void) {
        // Codex timestamps have one-second precision. Skip turns from before launch.
        lastScan = Int(start.timeIntervalSince1970.rounded(.up))
        events = SessionEvents(startedAt: lastScan)
        self.notify = notify
    }

    mutating func run(connectionChanged: @escaping (Bool) -> Void) async {
        while !Task.isCancelled {
            do {
                let socket = try await SessionSocket.connect(path: Self.socketPath)
                defer { socket.close() }
                while !Task.isCancelled {
                    try await scan(socket)
                    connectionChanged(true)
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                }
            } catch {
                if Task.isCancelled { return }
                connectionChanged(false)
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    mutating func scan(_ socket: some SessionReading, at date: Date = Date()) async throws {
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
        let missing = Array(loaded.subtracting(threads.keys))
        for start in stride(from: 0, to: missing.count, by: 100) {
            var args = filters
            args["includedThreadIds"] = Array(missing[start..<min(start + 100, missing.count)])
            let page: Page<MonitoredThread> = try await socket.request("thread/list", params: args)
            for thread in page.data { threads[thread.id] = thread }
        }

        for thread in threads.values {
            events.observe(thread).forEach(notify)
            var args: [String: Any] = ["threadId": thread.id, "limit": 16, "itemsView": "notLoaded"]
            repeat {
                let page: Page<MonitoredTurn>
                do { page = try await socket.request("thread/turns/list", params: args) }
                catch WatcherError.unavailable { break } // Archived or deleted between the two reads.
                for turn in page.data.reversed() {
                    if turn.status == "inProgress" || (turn.completedAt ?? 0) >= cutoff {
                        try await scanQuestions(socket, thread: thread, turn: turn, since: cutoff)
                    }
                    if let notice = events.observe(turn, in: thread, since: cutoff) { notify(notice) }
                }
                args["cursor"] = page.nextCursor
                if page.data.contains(where: { ($0.completedAt ?? now) < cutoff }) { break }
            } while args["cursor"] != nil
        }
        events.prune(before: cutoff, loaded: loaded)
        lastScan = now
    }

    private mutating func scanQuestions(_ socket: some SessionReading, thread: MonitoredThread,
                                        turn: MonitoredTurn, since cutoff: Int) async throws {
        // Desktop can post a question while continuing to work, without setting an active flag.
        var args: [String: Any] = ["threadId": thread.id, "turnId": turn.id, "sortDirection": "desc",
                                   "limit": 8, "deferOutput": [:] as [String: Any]]
        repeat {
            let page: Page<SessionItemEntry>
            do { page = try await socket.request("thread/items/list", params: args) }
            catch WatcherError.unavailable { return }
            for entry in page.data.reversed() {
                if let notice = events.observe(entry, in: thread, since: cutoff) { notify(notice) }
            }
            args["cursor"] = page.nextCursor
            if page.data.last?.time.map({ $0 < cutoff }) == true { break }
        } while args["cursor"] != nil
    }
}
