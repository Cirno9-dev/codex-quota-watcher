import CryptoKit
import Darwin
import Foundation

/// One short-lived stdio session per refresh. All blocking I/O runs on a worker queue.
struct CodexClient {
    private static var searchPaths: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let inherited = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        return inherited + ["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin",
                            home + "/.npm-global/bin", home + "/.volta/bin", "/usr/bin", "/bin"]
    }

    static func executable(_ name: String, paths: [String] = searchPaths) -> URL? {
        paths.map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static func fetch(paths: [String] = searchPaths) throws -> Snapshot {
        guard let cli = executable("codex", paths: paths)
        else { throw WatcherError.cliMissing }

        let process = Process()
        process.executableURL = cli
        process.arguments = ["app-server"]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = paths.joined(separator: ":")
        process.environment = env
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }

        let session = RPCSession(input: input.fileHandleForWriting, output: output.fileHandleForReading)
        let client = ["name": "codex_quota_watcher", "title": "Codex Quota Watcher", "version": "1.0"]
        let _: Empty = try session.request(1, "initialize", params: ["clientInfo": client])
        try session.send(["method": "initialized"])
        let auth: AccountResponse = try session.request(2, "account/read", params: ["refreshToken": false])
        guard let account = auth.account else { throw WatcherError.signedOut }
        guard account.type == "chatgpt" else { throw WatcherError.unsupportedAccount }
        let usage: UsageResponse = try session.request(3, "account/rateLimits/read")
        return Snapshot(windows: usage.windows, resetCredits: usage.rateLimitResetCredits, date: Date(), accountKey: account.key)
    }
}

private struct Empty: Decodable {}
private struct AccountResponse: Decodable {
    struct Account: Decodable {
        let type: String
        let email: String?
        let workspaceName: String?

        var key: String? {
            guard let email, !email.isEmpty else { return nil }
            let identity = email + "\u{0}" + (workspaceName ?? "")
            return Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
        }
    }
    let account: Account?
}

private final class RPCSession {
    private let input: FileHandle
    private let output: FileHandle
    private var buffer = Data()
    private let decoder = JSONDecoder()
    private let deadline = DispatchTime.now() + .seconds(20)

    init(input: FileHandle, output: FileHandle) {
        self.input = input
        self.output = output
    }

    func send(_ message: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(0x0a)
        try input.write(contentsOf: data)
    }

    func request<T: Decodable>(_ id: Int, _ method: String, params: [String: Any]? = nil) throws -> T {
        var message: [String: Any] = ["id": id, "method": method]
        if let params { message["params"] = params }
        try send(message)
        while true {
            let line = try nextLine()
            guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any],
                  object["method"] == nil, object["id"] as? Int == id else { continue }
            if let error = object["error"] as? [String: Any] {
                throw error["code"] as? Int == -32601 ? WatcherError.incompatible : WatcherError.unavailable
            }
            return try decoder.decode(Reply<T>.self, from: line).result
        }
    }

    private struct Reply<Value: Decodable>: Decodable { let result: Value }

    /// Keep partial lines across reads. A monotonic deadline also bounds a silent child.
    private func nextLine() throws -> Data {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline.uptimeNanoseconds else { throw WatcherError.timedOut }
            if let end = buffer.firstIndex(of: 0x0a) {
                let line = buffer[..<end]
                buffer.removeSubrange(...end)
                if !line.isEmpty { return Data(line) }
                continue
            }
            guard buffer.count < 2_097_152 else { throw WatcherError.incompatible }
            var fd = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let timeout = Int32((deadline.uptimeNanoseconds - now) / 1_000_000 + 1)
            let ready = poll(&fd, 1, timeout)
            if ready < 0 && errno == EINTR { continue }
            guard ready != 0 else { throw WatcherError.timedOut }
            guard ready > 0 else { throw WatcherError.disconnected }
            var chunk = [UInt8](repeating: 0, count: 8192)
            let count = read(fd.fd, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw WatcherError.disconnected }
            buffer.append(contentsOf: chunk.prefix(count))
        }
    }
}
