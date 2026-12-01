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

@Test func kittyFallbackSelectsOnlyTheVisibleLocalClient() throws {
    func client(_ pid: Int, _ flags: String, session: String = "$0", features: String = "RGB,focus") throws -> TerminalClient {
        let row = "100\t\(pid)\t/dev/ttys\(pid)\t\(session)\t\(flags)\t\(features)"
        return try #require(TerminalClient(row: row[...]))
    }
    let targetSession = try client(10, "attached,UTF-8")
    let visible = try client(11, "attached,focused,UTF-8", session: "$4")
    let otherHost = try client(12, "attached,focused,UTF-8")
    let local: Set<pid_t> = [10, 11]
    #expect(TerminalClient.focusedClient(in: [targetSession, visible, otherHost], hostClients: local)?.tty == visible.tty)
    #expect(TerminalClient.focusedClient(in: [targetSession, otherHost], hostClients: local) == nil)
    let ambiguous = try client(10, "attached,focused")
    #expect(TerminalClient.focusedClient(in: [ambiguous, visible], hostClients: local) == nil)
    let previouslyHidden = try client(11, "attached,UTF-8", session: "$4")
    #expect(TerminalClient.focusedClient(in: [ambiguous, visible], hostClients: local,
                                         beforeActivation: [ambiguous, previouslyHidden])?.tty == visible.tty)
    #expect(TerminalClient.focusedClient(in: [ambiguous], hostClients: local, beforeActivation: [ambiguous]) == nil)
    let unsupported = try client(11, "attached,focused", features: "RGB")
    #expect(TerminalClient.focusedClient(in: [unsupported], hostClients: local) == nil)
}
