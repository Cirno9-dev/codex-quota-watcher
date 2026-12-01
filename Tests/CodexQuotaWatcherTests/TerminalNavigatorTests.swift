import Foundation
import Testing
@testable import CodexQuotaWatcher

private func pane(_ title: String, id: Int = 1, directory: String = "/work/project",
                  socket: String = "/tmp/test-tmux") throws -> TerminalPane {
    let row = "$0\t@2\t%\(id)\tcodex\t\(directory)\t\(title)"
    return try #require(TerminalPane(socket: socket, row: row[...]))
}

@Test func paneUUIDTakesPrecedenceOverProjectAndTitle() throws {
    let session = TerminalSession(id: UUID(), title: "修复 | 构建", directory: "/work/project")
    let byName = try pane("⠹ 修复 | 构建 | project")
    let byID = try pane("✓ \(session.id) | project", id: 2)
    #expect(TerminalPane.match(session, in: [byName, byID]) == byID)
    #expect(TerminalPane.match(session, in: [byName]) == byName)
    #expect(byID.target == "$0:@2.%2")

    let duplicate = try pane("修复 | 构建 | project", socket: "/tmp/other-tmux")
    #expect(TerminalPane.match(session, in: [byName, duplicate]) == nil)
    let foreignID = try pane("修复 | 构建 | \(UUID()) | project")
    let wrongProject = try pane("修复 | 构建 | project", directory: "/other/project")
    #expect(TerminalPane.match(session, in: [foreignID, wrongProject]) == nil)
    #expect(TerminalPane(socket: "/tmp/test-tmux", row: "$0\t@2\t%1\tzsh\t/work/project\t修复 | 构建") == nil)
}

@Test func projectBasenameAloneCannotIdentifyAThread() throws {
    let session = TerminalSession(id: UUID(), title: "project", directory: "/work/project")
    let other = try pane("另一个会话 | project")
    let unnamed = try pane("⠹ project")
    let named = try pane("project | project")
    #expect(TerminalPane.match(session, in: [other, unnamed]) == nil)
    #expect(TerminalPane.match(session, in: [other, unnamed, named]) == named)
}

private struct DuplicateThreadNames: SessionReading {
    let id: UUID

    func request<T: Decodable>(_ method: String, params: [String: Any]) async throws -> T {
        var thread = ["id": id.uuidString, "name": "构建", "cwd": "/work/project"]
        let response: [String: Any]
        if method == "thread/read" {
            response = ["thread": thread]
        } else if method == "thread/list" {
            #expect(params["cwd"] as? String == thread["cwd"])
            if params["cursor"] == nil {
                response = ["data": [thread], "nextCursor": "next"]
            } else {
                thread["id"] = UUID().uuidString
                response = ["data": [thread]]
            }
        } else {
            throw WatcherError.incompatible
        }
        return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: response))
    }
}

@Test func duplicateThreadNameOnALaterPageDisablesTitleMatching() async throws {
    let id = UUID()
    let session = try await TerminalSession.resolve(id, using: DuplicateThreadNames(id: id))
    let candidate = try pane("构建 | project")
    #expect(TerminalPane.match(session, in: [candidate]) == nil)
}

@MainActor
@Test(arguments: [true, false])
func clickTriesTmuxBeforeOpeningDesktop(focused: Bool) async {
    let id = UUID()
    var attempts: [UUID] = []
    var urls: [String] = []
    await TerminalNavigator.open(id, focus: { target in
        attempts.append(target)
        return focused
    }, openURL: { url in
        #expect(attempts == [id])
        urls.append(url.absoluteString)
        return true
    })
    #expect(attempts == [id])
    #expect(urls == (focused ? [] : ["codex://threads/\(id.uuidString.lowercased())"]))
}

@Test func foregroundClientInAnotherSessionIsNeverARoute() throws {
    func client(_ pid: Int, session: String, window: String, activity: Int = 100) throws -> TerminalClient {
        let row = "\(activity)\t\(pid)\t/dev/ttys\(pid)\t\(session)\t\(window)\t%1\tattached,focused\tfocus"
        return try #require(TerminalClient(row: row[...]))
    }
    let target = try pane("target")
    let foreground = try client(11, session: "$4", window: "@7", activity: 999)
    let owner = try client(10, session: target.session, window: target.window)
    #expect(TerminalClient.attached(to: [target], in: [foreground]).isEmpty)
    #expect(TerminalClient.attached(to: [target], in: [foreground, owner]).map { $0.0.pid } == [owner.pid])

    let linked = try #require(TerminalPane(socket: target.socket, row: "$5\t@2\t%1\tcodex\t/work/project\ttarget"))
    let linkedOwner = try client(12, session: linked.session, window: "@8", activity: 500)
    let routes = TerminalClient.attached(to: [target, linked], in: [foreground, linkedOwner, owner])
    #expect(routes.map { $0.0.pid } == [owner.pid, linkedOwner.pid])
    #expect(routes.map { $0.1.target } == [target.target, linked.target])
    let reattached = try client(10, session: "$4", window: "@7")
    #expect(!reattached.sameAttachment(as: owner))
}
