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
    #expect(match?.1.target == expectedTarget)
}
