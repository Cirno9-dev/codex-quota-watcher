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
    static let format = ["client_activity", "client_pid", "client_tty", "session_id", "window_id", "pane_id", "client_flags",
                         "client_termfeatures"].map { "#{\($0)}" }.joined(separator: "\t")
    let activity: Int
    let pid: pid_t
    let tty: String
    let session: String
    let window: String
    let pane: String
    let focused: Bool
    let reportsFocus: Bool

    init?(row: Substring) {
        let fields = row.split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count == 8, let activity = Int(fields[0]), let pid = pid_t(fields[1]), pid > 0,
              fields[2].hasPrefix("/dev/tty") else { return nil }
        self.activity = activity
        self.pid = pid
        tty = String(fields[2])
        session = String(fields[3])
        window = String(fields[4])
        pane = String(fields[5])
        focused = fields[6].split(separator: ",").contains("focused")
        reportsFocus = fields[7].split(separator: ",").contains("focus")
    }

    func sameAttachment(as other: Self) -> Bool {
        pid == other.pid && tty == other.tty && session == other.session
    }

    static func attached(to panes: [TerminalPane], in clients: [Self]) -> [(Self, TerminalPane)] {
        let routes = clients.compactMap { client in
            panes.first { $0.session == client.session }.map { (client, $0) }
        }
        func priority(_ route: (Self, TerminalPane)) -> Int {
            let (client, target) = route
            guard client.window == target.window else { return 0 }
            return client.pane == target.pane ? 2 : 1
        }
        return routes.sorted {
            let left = priority($0), right = priority($1)
            if left != right { return left > right }
            return $0.0.activity > $1.0.activity
        }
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

    static func locatePane(for id: UUID, using tmux: URL) async -> (TerminalSession, [TerminalPane])? {
        func panes(_ socket: String) -> [TerminalPane] {
            (runTmux(tmux, socket: socket, ["list-panes", "-a", "-F", paneFormat]) ?? "")
                .split(separator: "\n").compactMap { TerminalPane(socket: socket, row: $0) }
        }
        let candidates = sockets().flatMap(panes)
        guard !candidates.isEmpty else { return nil }
        func match(_ session: TerminalSession) -> (TerminalSession, [TerminalPane])? {
            guard let pane = TerminalPane.match(session, in: candidates) else { return nil }
            // Keep each session through which a client can already reach this linked pane.
            return (session, candidates.filter { $0.socket == pane.socket && $0.pane == pane.pane })
        }
        if let byID = match(TerminalSession(id: id)) { return byID }
        do {
            let socket = try await SessionSocket.connect(path: SessionMonitor.socketPath)
            defer { socket.close() }
            let session = try await TerminalSession.resolve(id, using: socket)
            return match(session)
        } catch { return nil }
    }

    private static func focusPane(for id: UUID) async -> Bool {
        guard let tmux = CodexClient.executable("tmux"),
              let (session, panes) = await locatePane(for: id, using: tmux), let socket = panes.first?.socket
        else { return false }
        func run(_ args: [String]) -> String? { runTmux(tmux, socket: socket, args) }
        func listClients() -> [TerminalClient] {
            (run(["list-clients", "-F", TerminalClient.format]) ?? "").split(separator: "\n")
                .compactMap(TerminalClient.init(row:))
        }
        for (client, pane) in TerminalClient.attached(to: panes, in: listClients()) {
            guard let host = terminalHost(of: client.pid) else { continue }
            let focused: Bool
            if host.bundleIdentifier == "net.kovidgoyal.kitty" {
                focused = await focusKitty(host, client: client, run: run, listClients: listClients)
            } else {
                guard canFocus(host, tty: client.tty) else { continue }
                focused = await activateTerminal(host.processIdentifier)
            }
            // The user may have detached or switched sessions while the OS window was being raised.
            guard focused, let current = listClients().first(where: { $0.sameAttachment(as: client) }),
                  let row = run(["display-message", "-p", "-t", pane.target, paneFormat]),
                  let live = TerminalPane(socket: socket, row: row.prefix(while: { $0 != "\n" })),
                  live.target == pane.target, TerminalPane.match(session, in: [live]) != nil else { continue }
            if current.window == pane.window && current.pane == pane.pane { return true }
            // Both commands address the existing session. Neither can reattach a client.
            return run(["select-window", "-t", "\(pane.session):\(pane.window)", ";",
                        "select-pane", "-t", pane.target]) != nil
        }
        return false
    }

    private static func focusKitty(_ host: NSRunningApplication, client: TerminalClient,
                                   run: ([String]) -> String?, listClients: () -> [TerminalClient]) async -> Bool {
        let pid = host.processIdentifier
        if let bundle = host.bundleURL, let address = clientEnvironment(client.pid, key: "KITTY_LISTEN_ON"),
           address.hasPrefix("unix:"), let window = clientEnvironment(client.pid, key: "KITTY_WINDOW_ID"),
           let id = UInt32(window), id > 0 {
            let kitten = bundle.appendingPathComponent("Contents/MacOS/kitten")
            if output(kitten, ["@", "--to", address, "focus-window", "--match", "id:\(id)"]) != nil {
                return await activateTerminal(pid)
            }
        }
        if isOnlyTTY(client.tty, of: pid) { return await activateTerminal(pid) }

        // WINDOWID identifies the native window, which may also contain inactive kitty tabs.
        // Confirm that the same tmux client actually received focus before selecting its pane.
        guard client.reportsFocus,
              run(["show-options", "-sv", "focus-events"])?.trimmingCharacters(in: .whitespacesAndNewlines) == "on",
              let window = clientEnvironment(client.pid, key: "WINDOWID"), let id = CGWindowID(window), id > 0,
              let wasFront = await KittyNativeWindow.raise(id, in: host) else { return false }
        for _ in 0..<10 {
            let clients = listClients()
            if let current = clients.first(where: { $0.sameAttachment(as: client) }), current.focused,
               await KittyNativeWindow.isFront(id, in: host) {
                if !client.focused || current.activity > client.activity { return true }
                // tmux can retain an old focus flag on an inactive tab. Accept an unchanged
                // report only for the already-front window with no competing focused client.
                if wasFront && !clients.contains(where: {
                    $0.pid != client.pid && $0.focused && terminalHost(of: $0.pid)?.processIdentifier == pid
                }) { return true }
            }
            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return false }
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

    private static func canFocus(_ host: NSRunningApplication, tty: String) -> Bool {
        switch host.bundleIdentifier {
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
