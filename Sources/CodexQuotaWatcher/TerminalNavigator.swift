import AppKit

struct TerminalSession {
    let id: UUID
    var title: String?
    var directory: String?

    var desktopURL: URL { URL(string: "codex://threads/\(id.uuidString.lowercased())")! }

    /// Only use a name as a pane identifier if Codex confirms it is unique in this project.
    static func resolve(_ id: UUID, using socket: any SessionReading) async throws -> Self {
        struct Thread: Decodable { let id: UUID; let name: String?; let cwd: String }
        struct Read: Decodable { let thread: Thread }
        struct Page: Decodable { let data: [Thread]; let nextCursor: String? }
        let unidentified = Self(id: id)
        let current: Read = try await socket.request("thread/read", params: ["threadId": id.uuidString.lowercased()])
        let thread = current.thread
        guard thread.id == id, let name = thread.name, !name.isEmpty else { return unidentified }
        var args: [String: Any] = ["cwd": thread.cwd, "limit": 100, "useStateDbOnly": true,
                                   "sourceKinds": ["cli", "vscode", "exec", "appServer"]]
        var found = false
        repeat {
            let page: Page = try await socket.request("thread/list", params: args)
            for candidate in page.data where candidate.name == name {
                guard candidate.id == id else { return unidentified }
                found = true
            }
            args["cursor"] = page.nextCursor
        } while args["cursor"] != nil
        return found ? Self(id: id, title: name, directory: thread.cwd) : unidentified
    }
}

struct TerminalPane: Equatable {
    let socket: String
    let session: String
    let window: String
    let pane: String
    let directory: String
    let title: String

    init?(socket: String, row: Substring) {
        let f = row.split(separator: "\t", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
        guard f.count == 6, f[3] == "codex", f[0].hasPrefix("$"), f[1].hasPrefix("@"), f[2].hasPrefix("%") else { return nil }
        self.socket = socket
        (session, window, pane, directory, title) = (f[0], f[1], f[2], f[4], f[5])
    }

    var target: String { "\(session):\(window).\(pane)" }

    private static let statusSymbols = CharacterSet(charactersIn: "\u{2800}"..."\u{28ff}")
        .union(CharacterSet(charactersIn: "✓✔●◉○◌✦✳✻◇◆•⏺")).union(.whitespaces)

    private var sessionLabel: String {
        let text = String(title.unicodeScalars.drop(while: Self.statusSymbols.contains))
        let suffix = " | " + URL(fileURLWithPath: directory).lastPathComponent
        return text.hasSuffix(suffix) ? String(text.dropLast(suffix.count)) : text
    }

    private var displayedIDs: [UUID] {
        sessionLabel.components(separatedBy: " | ").compactMap(UUID.init(uuidString:))
    }

    static func match(_ target: TerminalSession, in panes: [Self]) -> Self? {
        // Linked windows can expose the same physical pane through several sessions.
        func unique(_ matches: [Self]) -> Self? {
            guard let first = matches.first,
                  matches.allSatisfy({ $0.socket == first.socket && $0.pane == first.pane }) else { return nil }
            return first
        }
        let byID = panes.filter { $0.displayedIDs == [target.id] }
        if !byID.isEmpty { return unique(byID) }
        guard let title = target.title, let directory = target.directory else { return nil }
        let matches = panes.filter { pane in
            // thread/list scoped name uniqueness to this exact cwd.
            pane.directory == directory && pane.displayedIDs.isEmpty && pane.sessionLabel == title
                && pane.title.trimmingCharacters(in: statusSymbols) != URL(fileURLWithPath: pane.directory).lastPathComponent
        }
        return unique(matches)
    }
}

struct TerminalClient {
    static let format = ["client_activity", "client_pid", "client_tty", "session_id", "client_flags",
                         "client_termfeatures"].map { "#{\($0)}" }.joined(separator: "\t")
    let activity: Int
    let pid: pid_t
    let tty: String
    let session: String
    private let focused: Bool
    private let reportsFocus: Bool

    init?(row: Substring) {
        let fields = row.split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count == 6, let activity = Int(fields[0]), let pid = pid_t(fields[1]), pid > 0,
              fields[2].hasPrefix("/dev/tty") else { return nil }
        self.activity = activity
        self.pid = pid
        tty = String(fields[2])
        session = String(fields[3])
        focused = fields[4].split(separator: ",").contains("focused")
        reportsFocus = fields[5].split(separator: ",").contains("focus")
    }

    static func focusedClient(in clients: [Self], hostClients: Set<pid_t>, beforeActivation: [Self]? = nil) -> Self? {
        let matches = clients.filter { client in
            guard hostClients.contains(client.pid), client.focused else { return false }
            // tmux may retain an old focused flag on a hidden client. When activating kitty,
            // require a new focus report or fresh activity on a still-focused client.
            guard let beforeActivation else { return true }
            guard let old = beforeActivation.first(where: { $0.pid == client.pid && $0.tty == client.tty }) else { return false }
            return !old.focused || client.activity > old.activity
        }
        guard matches.count == 1, let client = matches.first, client.reportsFocus else { return nil }
        return client
    }
}

enum TerminalNavigator {
    private static let paneFormat = ["session_id", "window_id", "pane_id", "pane_current_command",
                                     "pane_current_path", "pane_title"].map { "#{\($0)}" }.joined(separator: "\t")

    @MainActor static func open(_ id: UUID,
        focus: @MainActor (UUID) async -> Bool = focusInTmux,
        openURL: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }) async {
        guard !(await focus(id)) else { return }
        if !openURL(TerminalSession(id: id).desktopURL) { NSLog("无法打开 Codex 会话链接") }
    }

    @MainActor private static func focusInTmux(_ id: UUID) async -> Bool {
        await Task.detached { await focusPane(for: id) }.value
    }

    @MainActor private static func activateTerminal(_ pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return app.isActive || app.activate(options: [.activateIgnoringOtherApps])
    }

    /// Run the local terminal commands off the UI thread. A stale tmux server must not stall a click.
    private static func output(_ executable: URL, _ args: [String]) -> String? {
        let process = Process(), pipe = Pipe()
        process.executableURL = executable
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: timeout)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timeout.cancel()
        return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }

    private static func sockets() -> Set<String> {
        let env = ProcessInfo.processInfo.environment, fm = FileManager.default
        let directory = URL(fileURLWithPath: env["TMUX_TMPDIR"] ?? "/tmp").appendingPathComponent("tmux-\(getuid())")
        var paths = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        if let inherited = env["TMUX"]?.split(separator: ",").first {
            paths.append(URL(fileURLWithPath: String(inherited)))
        }
        return Set(paths.compactMap { url in
            let path = url.resolvingSymlinksInPath().path
            guard let a = try? fm.attributesOfItem(atPath: path), a[.type] as? FileAttributeType == .typeSocket,
                  (a[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else { return nil }
            return path
        })
    }

    // A menu bar app may have no UTF-8 locale. tmux otherwise replaces tabs and Unicode with underscores.
    private static func runTmux(_ tmux: URL, socket: String, _ args: [String]) -> String? {
        output(tmux, ["-u", "-N", "-S", socket] + args)
    }

    static func locatePane(for id: UUID, using tmux: URL) async -> (TerminalSession, TerminalPane)? {
        func panes(_ socket: String) -> [TerminalPane] {
            (runTmux(tmux, socket: socket, ["list-panes", "-a", "-F", paneFormat]) ?? "")
                .split(separator: "\n").compactMap { TerminalPane(socket: socket, row: $0) }
        }
        let candidates = sockets().flatMap(panes)
        guard !candidates.isEmpty else { return nil }
        let byID = TerminalSession(id: id)
        if let pane = TerminalPane.match(byID, in: candidates) { return (byID, pane) }
        do {
            let socket = try await SessionSocket.connect(path: SessionMonitor.socketPath)
            defer { socket.close() }
            let session = try await TerminalSession.resolve(id, using: socket)
            return TerminalPane.match(session, in: candidates).map { (session, $0) }
        } catch { return nil }
    }

    private static func focusPane(for id: UUID) async -> Bool {
        guard let tmux = CodexClient.executable("tmux"),
              let (session, pane) = await locatePane(for: id, using: tmux) else { return false }
        func run(_ args: [String]) -> String? { runTmux(tmux, socket: pane.socket, args) }
        func listClients() -> [TerminalClient] {
            (run(["list-clients", "-F", TerminalClient.format]) ?? "").split(separator: "\n")
                .compactMap(TerminalClient.init(row:))
        }
        func selectPane(in client: TerminalClient) -> Bool {
            guard let row = run(["display-message", "-p", "-t", pane.target, paneFormat]),
                  let current = TerminalPane(socket: pane.socket, row: row.prefix(while: { $0 != "\n" })),
                  current.target == pane.target, TerminalPane.match(session, in: [current]) != nil else { return false }
            return run(["switch-client", "-E", "-c", client.tty, "-t", pane.target]) != nil
        }
        let clients = listClients().sorted {
            if ($0.session == pane.session) != ($1.session == pane.session) { return $0.session == pane.session }
            return $0.activity > $1.activity
        }
        var kittyHosts: [pid_t] = []
        var kittyClients: [pid_t: Set<pid_t>] = [:]
        for client in clients {
            guard let host = terminalHost(of: client.pid) else { continue }
            if canFocus(host, client: client.pid, tty: client.tty), selectPane(in: client),
               await activateTerminal(host.processIdentifier) { return true }

            if host.bundleIdentifier == "net.kovidgoyal.kitty" {
                let pid = host.processIdentifier
                if kittyClients[pid] == nil { kittyHosts.append(pid) }
                kittyClients[pid, default: []].insert(client.pid)
            }
        }

        // With multiple kitty tabs and no remote control, let the visible tmux client
        // show the exact target. Only tmux focus reports from this local host are eligible.
        guard !kittyHosts.isEmpty,
              run(["show-options", "-sv", "focus-events"])?.trimmingCharacters(in: .whitespacesAndNewlines) == "on"
        else { return false }
        for host in kittyHosts {
            let alreadyFront = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier == host }
            let beforeActivation = alreadyFront ? nil : listClients()
            guard let owned = kittyClients[host], await activateTerminal(host) else { continue }
            for _ in 0..<10 {
                let front = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier == host }
                if front, let focused = TerminalClient.focusedClient(in: listClients(), hostClients: owned,
                                                                     beforeActivation: beforeActivation) {
                    return selectPane(in: focused)
                }
                do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return false }
            }
        }
        return false
    }

    private static func terminalHost(of pid: pid_t) -> NSRunningApplication? {
        var parent = pid
        while parent > 1 {
            if let app = NSRunningApplication(processIdentifier: parent), app.activationPolicy == .regular { return app }
            var info = proc_bsdinfo()
            guard proc_pidinfo(parent, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout.size(ofValue: info))) > 0,
                  info.pbi_ppid != parent else { return nil }
            parent = pid_t(info.pbi_ppid)
        }
        return nil
    }

    /// When the terminal owns only this TTY, bringing its app forward is sufficient.
    private static func isOnlyTTY(_ tty: String, of host: pid_t) -> Bool {
        var device = stat()
        guard stat(tty, &device) == 0 else { return false }
        var children = [pid_t](repeating: 0, count: 256)
        let count = proc_listchildpids(host, &children, Int32(children.count * MemoryLayout<pid_t>.size))
        guard count > 0, count < children.count else { return false }
        let terminals = children.prefix(Int(count)).compactMap { pid -> UInt32? in
            var info = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout.size(ofValue: info))) > 0,
                  info.e_tdev != UInt32.max else { return nil }
            return info.e_tdev
        }
        return Set(terminals) == [UInt32(bitPattern: device.st_rdev)]
    }

    private static func canFocus(_ host: NSRunningApplication, client: pid_t, tty: String) -> Bool {
        switch host.bundleIdentifier {
        case "net.kovidgoyal.kitty":
            if isOnlyTTY(tty, of: host.processIdentifier) { return true }
            // If enabled, kitty remote control can select the exact native tab/window as well.
            guard let bundle = host.bundleURL, let address = clientEnvironment(client, key: "KITTY_LISTEN_ON"),
                  address.hasPrefix("unix:"), let window = clientEnvironment(client, key: "KITTY_WINDOW_ID"),
                  let id = Int(window), id > 0 else { return false }
            let kitten = bundle.appendingPathComponent("Contents/MacOS/kitten")
            return output(kitten, ["@", "--to", address, "focus-window", "--match", "id:\(id)"]) != nil
        case "com.apple.Terminal":
            if isOnlyTTY(tty, of: host.processIdentifier) { return true }
            let script = """
            on run argv
                tell application id "com.apple.Terminal"
                    repeat with w in windows
                        repeat with t in tabs of w
                            if tty of t is (item 1 of argv) then
                                set selected tab of w to t
                                set index of w to 1
                                return "found"
                            end if
                        end repeat
                    end repeat
                end tell
            end run
            """
            return output(URL(fileURLWithPath: "/usr/bin/osascript"), ["-e", script, tty])?.hasPrefix("found") == true
        case "com.googlecode.iterm2", "com.mitchellh.ghostty", "org.alacritty", "com.github.wez.wezterm":
            return isOnlyTTY(tty, of: host.processIdentifier)
        default: return false
        }
    }

    private static func clientEnvironment(_ pid: pid_t, key: String) -> String? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size >= 4 else { return nil }
        var data = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &data, &size, nil, 0) == 0 else { return nil }
        let argc = data.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc >= 0 else { return nil }
        // Skip the executable path and argv. Read only the requested terminal-routing field.
        let strings = data[4..<size].split(separator: 0).dropFirst(1 + Int(argc))
        let prefix = Array((key + "=").utf8)
        guard let entry = strings.first(where: { $0.starts(with: prefix) }) else { return nil }
        return String(decoding: entry.dropFirst(prefix.count), as: UTF8.self)
    }
}
