import AppKit
import Foundation
import Testing
@testable import CodexQuotaWatcher

@Test(.enabled(if: ProcessInfo.processInfo.environment["QUOTA_TEST_LIVE_DAEMON"] == "1"))
func readLocalDaemonWithoutChangingThreads() async throws {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let socket = try await SessionSocket.connect(path: home.appendingPathComponent(".codex/app-server-control/app-server-control.sock").path)
    defer { socket.close() }
    var observer = SessionMonitor { _ in }
    let result = try await observer.scan(socket)
    #expect(result.issue == nil)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["QUOTA_TEST_TMUX_THREAD"] != nil))
func locatesLiveTmuxPaneWithoutSwitchingWindows() async throws {
    let env = ProcessInfo.processInfo.environment
    let id = try #require(env["QUOTA_TEST_TMUX_THREAD"].flatMap(UUID.init(uuidString:)))
    let expectedTarget = try #require(env["QUOTA_TEST_TMUX_TARGET"])
    let tmux = try #require(CodexClient.executable("tmux"))
    let match = await TerminalNavigator.locatePane(for: id, using: tmux)
    #expect(match?.1.contains { $0.target == expectedTarget } == true)
}

/// Explicitly opt in: exercises foreground activation and changes the visible tmux target.
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["QUOTA_TEST_TMUX_FOCUS"] == "1"))
func opensLiveTmuxPaneInForegroundKitty() async throws {
    let env = ProcessInfo.processInfo.environment
    let id = try #require(env["QUOTA_TEST_TMUX_THREAD"].flatMap(UUID.init(uuidString:)))
    let target = try #require(env["QUOTA_TEST_TMUX_TARGET"])
    let tmux = try #require(CodexClient.executable("tmux"))
    let located = await TerminalNavigator.locatePane(for: id, using: tmux)
    let pane = try #require(located?.1.first { $0.target == target })

    func clients() throws -> [TerminalClient] {
        let process = Process(), output = Pipe()
        process.executableURL = tmux
        process.arguments = ["-u", "-N", "-S", pane.socket, "list-clients", "-F", TerminalClient.format]
        process.standardOutput = output
        try process.run()
        let rows = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return rows.split(separator: "\n").compactMap(TerminalClient.init(row:))
    }
    let before = try clients()
    let owners = before.filter { $0.session == pane.session }
    try #require(!owners.isEmpty)
    let previousApp = NSWorkspace.shared.frontmostApplication
    defer {
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "net.kovidgoyal.kitty",
           let previousApp, !previousApp.isActive { _ = previousApp.activate(options: [.activateIgnoringOtherApps]) }
    }
    var fallback: URL?
    await TerminalNavigator.open(id, openURL: { fallback = $0; return true })
    #expect(fallback == nil)
    #expect(NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "net.kovidgoyal.kitty")
    let after = try clients()
    #expect(after.contains { client in
        client.focused && client.window == pane.window && client.pane == pane.pane
            && owners.contains(where: { $0.sameAttachment(as: client) })
    })
    for other in before where other.session != pane.session {
        let unchanged = try #require(after.first { $0.sameAttachment(as: other) })
        #expect(unchanged.window == other.window)
        #expect(unchanged.pane == other.pane)
    }
}
