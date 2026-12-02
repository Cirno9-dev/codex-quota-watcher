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
        struct Input: Decodable {
            let type: String
            let text: String?
        }
        let id: String
        let type: String
        let delivery: String?
        let questions: [Question]?
        let content: [Input]?

        private enum CodingKeys: String, CodingKey { case id, type, delivery, questions, content }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            type = try values.decode(String.self, forKey: .type)
            delivery = type == "agentMessage" ? try values.decodeIfPresent(String.self, forKey: .delivery) : nil
            questions = delivery == "async" ? try values.decodeIfPresent([Question].self, forKey: .questions) : nil
            content = type == "userMessage" ? try values.decodeIfPresent([Input].self, forKey: .content) : nil
        }
    }
    let item: Item
    let startedAtMs: Int?
    let completedAtMs: Int?
    var isQuestion: Bool {
        item.type == "agentMessage" && item.delivery == "async" && item.questions?.isEmpty == false
    }
    var time: Int? { (completedAtMs ?? startedAtMs).map { $0 / 1000 } }
}

private struct QuestionID: Hashable, Codable {
    let item: String
    let index: Int
}

private struct QuestionChanges {
    var asked: Set<QuestionID> = []
    var answered: Set<QuestionID> = []

    private struct Reply: Decodable {
        let questionItemId: String
        let answer: String?
    }

    mutating func observe(_ entry: SessionItemEntry, includeQuestion: Bool) {
        let item = entry.item
        if includeQuestion, entry.isQuestion, let questions = item.questions {
            for index in questions.indices { asked.insert(QuestionID(item: item.id, index: index)) }
        }
        guard item.type == "userMessage" else { return }
        let open = "<send_user_message_question_reply>", close = "</send_user_message_question_reply>"
        for input in item.content ?? [] where input.type == "text" {
            guard let text = input.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  text.hasPrefix(open), text.hasSuffix(close) else { continue }
            let body = text.dropFirst(open.count).dropLast(close.count)
            guard let replies = try? JSONDecoder().decode([Reply].self, from: Data(body.utf8)) else { continue }
            for reply in replies where reply.answer?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                // Codex encodes the tool name, originating item ID and question index as a JSON tuple.
                guard let parts = try? JSONSerialization.jsonObject(with: Data(reply.questionItemId.utf8)) as? [Any],
                      parts.count == 3, parts[0] as? String == "request_user_input_async",
                      let id = parts[1] as? String, let index = parts[2] as? Int else { continue }
                answered.insert(QuestionID(item: id, index: index))
            }
        }
    }
}

private struct UnansweredQuestions: Codable, Equatable {
    let ids: Set<QuestionID>
    // Replay from here after restarting to pick up replies received while the watcher was closed.
    let since: Int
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
    private var loadedTurns: [String: Set<String>] = [:]
    private var unanswered: [String: UnansweredQuestions]
    private let defaults: UserDefaults?
    private static let questionsKey = "sessionMonitor.unansweredQuestions"
    private let notify: (SessionNotice) async -> Void

    init(start: Date = Date(), defaults: UserDefaults? = nil, notify: @escaping (SessionNotice) async -> Void) {
        // Codex timestamps have one-second precision. Skip turns from before launch.
        lastScan = Int(start.timeIntervalSince1970.rounded(.up))
        events = SessionEvents(startedAt: lastScan)
        self.defaults = defaults
        unanswered = defaults?.data(forKey: Self.questionsKey).flatMap {
            try? JSONDecoder().decode([String: UnansweredQuestions].self, from: $0)
        } ?? [:]
        retrySince = unanswered.mapValues(\.since)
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
        let missing = Array(loaded.union(retrySince.keys).union(unanswered.keys).subtracting(threads.keys))
        var lookupFilters = filters
        // An ID can still exist after the user changes their default model provider.
        lookupFilters["modelProviders"] = [String]()
        for start in stride(from: 0, to: missing.count, by: 100) {
            var args = lookupFilters
            args["includedThreadIds"] = Array(missing[start..<min(start + 100, missing.count)])
            repeat {
                let page: Page<MonitoredThread> = try await socket.request("thread/list", params: args)
                for thread in page.data { threads[thread.id] = thread }
                args["cursor"] = page.nextCursor
            } while args["cursor"] != nil
        }

        var result = SessionScan()
        var nextUnanswered = unanswered.filter { threads[$0.key] != nil }
        var nextLoadedTurns: [String: Set<String>] = [:]
        var nextRetry = retrySince.filter { threads[$0.key] != nil }
        for thread in threads.values {
            let since = retrySince[thread.id] ?? cutoff
            let history = try await scanTurns(socket, thread: thread, since: since, now: now, loaded: loaded.contains(thread.id))
            if let error = history.error {
                // The history API has used the same RPC code for missing threads and unrelated errors.
                // Recheck membership before treating a failed history read as an archive/deletion race.
                var lookup = lookupFilters
                lookup["includedThreadIds"] = [thread.id]
                lookup["archived"] = false
                let check: Page<MonitoredThread> = try await socket.request("thread/list", params: lookup)
                guard check.data.contains(where: { $0.id == thread.id }) else {
                    nextRetry[thread.id] = nil
                    nextUnanswered[thread.id] = nil
                    continue
                }
                result.issue = error.summary
                nextRetry[thread.id] = since
            } else { nextRetry[thread.id] = nil }
            let before = unanswered[thread.id]?.ids ?? []
            let remaining = before.union(history.changes.asked).subtracting(history.changes.answered)
            if remaining != before {
                let resumeFrom = nextRetry[thread.id] ?? (now - 10)
                nextUnanswered[thread.id] = remaining.isEmpty ? nil : UnansweredQuestions(ids: remaining, since: resumeFrom)
            }
            if loaded.contains(thread.id) {
                nextLoadedTurns[thread.id] = history.error == nil ? history.active : loadedTurns[thread.id]
            }
            for notice in events.observe(thread) { await notify(notice) }
            if let pending = PendingSession(thread, asyncQuestion: nextUnanswered[thread.id] != nil) {
                result.pending.append(pending)
            }
        }
        result.pending.sort { $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name }
        retrySince = nextRetry
        events.prune(before: cutoff, retrySince: retrySince, waitingIDs: Set(result.pending.map(\.id)))
        loadedTurns = nextLoadedTurns
        if nextUnanswered != unanswered {
            unanswered = nextUnanswered
            if unanswered.isEmpty { defaults?.removeObject(forKey: Self.questionsKey) }
            else if let data = try? JSONEncoder().encode(unanswered) { defaults?.set(data, forKey: Self.questionsKey) }
        }
        lastScan = now
        return result
    }

    private mutating func scanTurns(_ socket: some SessionReading, thread: MonitoredThread, since cutoff: Int, now: Int, loaded: Bool)
        async throws -> (active: Set<String>, changes: QuestionChanges, error: SessionRPCError?) {
        let previous = loadedTurns[thread.id]
        var activeTurns: Set<String> = []
        var changes = QuestionChanges()
        var failure: SessionRPCError?
        var args: [String: Any] = ["threadId": thread.id, "limit": 16, "itemsView": "notLoaded"]
        repeat {
            let page: Page<MonitoredTurn>
            do { page = try await socket.request("thread/turns/list", params: args) }
            catch let error as SessionRPCError { return (activeTurns, changes, error) }
            let newest = args["cursor"] == nil ? page.data.first?.id : nil
            for turn in page.data.reversed() {
                let active = turn.status == "inProgress"
                if active { activeTurns.insert(turn.id) }
                let needsHistory = loaded && (active && previous?.contains(turn.id) != true
                    || previous == nil && newest == turn.id)
                let endTime = turn.endTime(previouslyActive: previous?.contains(turn.id) == true, now: now)
                let checkForReply = newest == turn.id && unanswered[thread.id] != nil
                guard needsHistory || active || checkForReply || (endTime ?? turn.startedAt ?? 0) >= cutoff else { continue }
                do {
                    try await scanQuestions(socket, thread: thread, turn: turn, since: cutoff,
                                            needsHistory: needsHistory, changes: &changes)
                } catch let error as SessionRPCError {
                    failure = error
                }
                if let notice = events.observe(turn, in: thread, endTime: endTime, since: cutoff) { await notify(notice) }
            }
            args["cursor"] = page.nextCursor
            if page.data.contains(where: { ($0.completedAt ?? cutoff) < cutoff }) { break }
        } while args["cursor"] != nil
        return (activeTurns, changes, failure)
    }

    private mutating func scanQuestions(_ socket: some SessionReading, thread: MonitoredThread,
        turn: MonitoredTurn, since cutoff: Int, needsHistory: Bool, changes: inout QuestionChanges) async throws {
        var args: [String: Any] = ["threadId": thread.id, "turnId": turn.id, "sortDirection": "desc",
                                   "limit": 8, "deferOutput": [:] as [String: Any]]
        repeat {
            let page: Page<SessionItemEntry> = try await socket.request("thread/items/list", params: args)
            for entry in page.data.reversed() {
                changes.observe(entry, includeQuestion: needsHistory || (entry.time ?? 0) >= cutoff)
                if let notice = events.observe(entry, in: thread, since: cutoff) { await notify(notice) }
            }
            args["cursor"] = page.nextCursor
            if !needsHistory, page.data.last?.time.map({ $0 < cutoff }) == true { break }
        } while args["cursor"] != nil
    }
}
