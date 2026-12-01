import Foundation
import Testing
@testable import CodexQuotaWatcher

@Test func selectsCodexBucketAndMostConstrainedWindow() throws {
    let data = Data("""
    {"rateLimits":{"primary":{"usedPercent":100}},
     "rateLimitsByLimitId":{"codex":{
       "primary":{"usedPercent":28,"windowDurationMins":300,"resetsAt":1740000000},
       "secondary":{"usedPercent":82,"windowDurationMins":10080}},
       "another":{"primary":{"usedPercent":99}}}}
    """.utf8)
    let windows = try JSONDecoder().decode(UsageResponse.self, from: data).windows
    #expect(windows.map(\.title) == ["5 小时额度", "每周额度"])
    #expect(windows.map(\.remaining) == [72, 18])
    #expect(windows.first?.reset?.timeIntervalSince1970 == 1_740_000_000)
    #expect(Snapshot(windows: windows, resetCredits: nil, date: Date()).limitingWindow?.remaining == 18)
}

@Test func supportsSparseAndLegacyResponses() throws {
    func windows(_ json: String) throws -> [QuotaWindow] {
        try JSONDecoder().decode(UsageResponse.self, from: Data(json.utf8)).windows
    }
    #expect(try windows(#"{"rateLimits":{"primary":null,"secondary":null}}"#).isEmpty)
    let exhausted = try windows(#"{"rateLimits":{"secondary":{"usedPercent":100}}}"#)
    #expect(exhausted.count == 1)
    #expect(exhausted.first?.remaining == 0)
    #expect(exhausted.first?.title == "次周期额度")
    #expect(exhausted.first?.reset == nil)
}

/// Exercise the actual pipes, handshake, newline framing and EOF handling with a local fixture.
private func fetchWithCLI(account: String, quota: String = "") throws -> Snapshot {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let cli = dir.appendingPathComponent("codex")
    let script = """
    #!/bin/sh
    step() {
        IFS= read -r line || exit 1
        case "$line" in *"$1"*) ;; *) exit 2 ;; esac
    }
    step '"initialize"'
    echo '{"id":1,"result":{}}'
    step '"initialized"'
    step '"id":2'
    printf '%s\\n' '{"method":"account/updated","params":{}}'
    printf '%s' '{"id":2,'
    /bin/sleep 0.02
    echo '"result":{"account":\(account)}}'
    step '"id":3'
    \(quota)
    """
    try script.write(to: cli, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
    return try CodexClient.fetch(paths: [dir.path])
}

@Test func readsFramedQuotaReply() throws {
    let result = try fetchWithCLI(account: #"{"type":"chatgpt"}"#, quota: """
    echo '{"id":3,"result":{"rateLimits":{"primary":{"usedPercent":16,"windowDurationMins":10080}},"rateLimitResetCredits":{"availableCount":3,"credits":[{"title":"Full reset","expiresAt":1800000000}]}}}'
    """)
    #expect(result.limitingWindow?.remaining == 84)
    #expect(result.resetCredits?.availableCount == 3)
    #expect(result.resetCredits?.credits?.count == 1)
    #expect(result.resetCredits?.credits?.first?.title == "Full reset")
    #expect(result.resetCredits?.credits?.first?.expiresAt == 1_800_000_000)
}

@Test func distinguishesUnavailableCountOnlyAndEmptyResetCards() throws {
    func cards(_ fields: String) throws -> ResetCredits? {
        let data = Data("{\"rateLimits\":{}\(fields)}".utf8)
        return try JSONDecoder().decode(UsageResponse.self, from: data).rateLimitResetCredits
    }
    #expect(try cards("") == nil)
    #expect(try cards(#","rateLimitResetCredits":null"#) == nil)
    let countOnly = try cards(#","rateLimitResetCredits":{"availableCount":2,"credits":null}"#)
    #expect(countOnly?.availableCount == 2)
    #expect(countOnly?.credits == nil)
    let empty = try cards(#","rateLimitResetCredits":{"availableCount":0,"credits":[]}"#)
    #expect(empty?.availableCount == 0)
    #expect(empty?.credits?.isEmpty == true)
}

@Test func distinguishesLoginAndTransportFailures() {
    #expect(throws: WatcherError.signedOut) { try fetchWithCLI(account: "null") }
    #expect(throws: WatcherError.unsupportedAccount) { try fetchWithCLI(account: #"{"type":"apiKey"}"#) }
    #expect(throws: WatcherError.disconnected) { try fetchWithCLI(account: #"{"type":"chatgpt"}"#) }
    #expect(throws: WatcherError.incompatible) {
        try fetchWithCLI(account: #"{"type":"chatgpt"}"#, quota: #"echo '{"id":3,"error":{"code":-32601}}'"#)
    }
    #expect(throws: WatcherError.cliMissing) { try CodexClient.fetch(paths: []) }
}
