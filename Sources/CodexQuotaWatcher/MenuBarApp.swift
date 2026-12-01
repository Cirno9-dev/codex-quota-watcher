import AppKit
import ServiceManagement

@MainActor
final class MenuBarApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let menu = NSMenu()
    private var item: NSStatusItem!
    private var appearanceObservation: NSKeyValueObservation?
    private var timer: Timer?
    private var snapshot: Snapshot?
    private var failure: WatcherError?
    private var refreshing = false
    private var refreshAfterWake = false
    private let quotaAlerts = QuotaAlerts()
    private let notifications = SessionNotifications()

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "CodexQuotaWatcher"
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        appearanceObservation = item.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor in self?.renderIcon() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(woke),
            name: NSWorkspace.didWakeNotification, object: nil)
        notifications.changed = { [weak self] in self?.renderMenu() }
        notifications.authorizationGranted = { [weak self] in self?.refresh() }
        notifications.start()
        refresh()
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        notifications.stop()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func menuWillOpen(_ menu: NSMenu) {
        Task { await notifications.checkPermission() }
        renderMenu()
    }

    @objc private func woke() {
        if refreshing { refreshAfterWake = true } else { refresh() }
    }

    @objc private func refresh() {
        guard !refreshing else { return }
        refreshing = true
        timer?.invalidate()
        render()
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try CodexClient.fetch() }
            DispatchQueue.main.async { self.finished(result) }
        }
    }

    private func finished(_ result: Result<Snapshot, Error>) {
        refreshing = false
        switch result {
        case .success(let value):
            snapshot = value
            failure = nil
            checkQuotaAlerts(value)
        case .failure(let error):
            let reason = error as? WatcherError ?? (error is DecodingError ? .incompatible : .unavailable)
            failure = reason
            if reason.clearsSnapshot { snapshot = nil; quotaAlerts.resetAccount() }
        }
        if refreshAfterWake {
            refreshAfterWake = false
            refresh()
            return
        }
        render()
        let now = Date()
        let reset = snapshot?.windows.compactMap(\.reset).filter { $0 > now }.min()
        let delay = min(300, (reset?.timeIntervalSince(now) ?? 300) + 1)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private var summary: String {
        if let window = snapshot?.limitingWindow {
            let stale = failure == nil ? "" : "（数据已过期）"
            return "\(window.title)剩余 \(window.remaining)%\(stale)"
        }
        return failure?.localizedDescription ?? (refreshing ? "正在读取额度…" : "当前账号暂无额度窗口")
    }

    private func renderIcon() {
        guard let button = item.button else { return }
        let remaining = snapshot?.limitingWindow?.remaining
        button.image = QuotaRing.image(remaining: remaining, stale: failure != nil && remaining != nil,
                                      appearance: button.effectiveAppearance)
        button.imagePosition = .imageOnly
        button.toolTip = "Codex · \(summary)"
        button.setAccessibilityLabel("Codex 额度，\(summary)")
    }

    private func render() {
        renderIcon()
        renderMenu()
    }

    private func renderMenu() {
        menu.removeAllItems()
        info("Codex 额度", weight: .semibold)

        if let snapshot, !snapshot.windows.isEmpty {
            for window in snapshot.windows {
                let detail = window.reset.map { Self.dateText($0) + " 重置" } ?? "重置时间未知"
                info("\(window.title)　剩余 \(window.remaining)%", detail: detail)
            }
        } else if failure == nil {
            info(summary)
        }
        if let snapshot {
            menu.addItem(.separator())
            if let cards = snapshot.resetCredits {
                info("重置卡　可用 \(cards.availableCount) 张")
                for card in cards.credits ?? [] {
                    let expiry = card.expiresAt.map { Self.dateText(Date(timeIntervalSince1970: $0)) + " 到期" }
                    info(card.title ?? "额度重置卡", detail: expiry ?? "长期有效")
                }
            } else {
                info("重置卡　暂无数据")
            }
        }
        if let failure {
            let detail: String?
            switch failure {
            case .signedOut, .unsupportedAccount: detail = "在终端运行 codex login 后刷新"
            case .cliMissing: detail = "安装 Codex CLI 后刷新"
            default: detail = snapshot == nil ? nil : "数据已过期，显示上次读数"
            }
            info(failure.localizedDescription, detail: detail)
        }
        menu.addItem(.separator())
        if let snapshot { info("上次更新于 " + Self.dateText(snapshot.date)) }
        let refreshItem = action(refreshing ? "正在刷新…" : "立即刷新", #selector(refresh), key: "r")
        refreshItem.isEnabled = !refreshing
        action("低额度提醒设置…", #selector(configureQuotaAlerts))
        menu.addItem(.separator())
        addPendingSessions()
        if let issue = notifications.monitorIssue { info(issue) }
        if let issue = notifications.deliveryIssue { info(issue) }
        if notifications.denied {
            action("系统通知已关闭 · 打开通知设置…", #selector(openNotificationSettings))
        } else if notifications.permissionError {
            action("重新启用通知…", #selector(retryNotifications))
        }
        let status = SMAppService.mainApp.status
        let login = action("登录时启动", #selector(toggleLogin))
        login.state = status == .enabled ? .on : (status == .requiresApproval ? .mixed : .off)
        if status == .requiresApproval {
            action("在系统设置中允许登录项…", #selector(openLoginSettings))
        }
        menu.addItem(.separator())
        action("退出 Codex 额度监视器", #selector(quit), key: "q")
    }

    private func checkQuotaAlerts(_ snapshot: Snapshot) {
        guard notifications.authorized else { return }
        for alert in quotaAlerts.observe(snapshot) {
            notifications.submit(alert.request, whileRelevant: { [quotaAlerts] in quotaAlerts.isCurrent(alert) }) {
                [quotaAlerts] in quotaAlerts.accepted(alert)
            }
        }
    }

    @objc private func configureQuotaAlerts() {
        let alert = NSAlert()
        alert.messageText = "低额度与恢复提醒"
        alert.informativeText = "输入 1–99 的剩余百分比，0 表示关闭。额度降至阈值时提醒一次，回升至阈值以上时提醒恢复。"
        let periods = QuotaPeriod.allCases
        let fields = periods.map { NSTextField(string: String(quotaAlerts.threshold(for: $0))) }
        let rows: [[NSView]] = zip(periods, fields).map { period, field in
            field.widthAnchor.constraint(equalToConstant: 56).isActive = true
            return [NSTextField(labelWithString: period.title), field, NSTextField(labelWithString: "%")]
        }
        let grid = NSGridView(views: rows)
        grid.frame.size = grid.fittingSize
        alert.accessoryView = grid
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = fields.first
        while alert.runModal() == .alertFirstButtonReturn {
            let values = fields.compactMap { Int($0.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) }
            guard values.count == fields.count, values.allSatisfy({ (0...99).contains($0) }) else {
                alert.informativeText = "请输入 0 到 99 的整数。0 表示关闭该周期的提醒。"
                continue
            }
            for (period, value) in zip(periods, values) { quotaAlerts.setThreshold(value, for: period) }
            refresh()
            return
        }
    }

    private func addPendingSessions() {
        let sessions = notifications.pendingSessions
        guard !sessions.isEmpty else {
            let detail = notifications.monitorIssue != nil ? "暂时无法更新" : (notifications.hasScan ? "暂无" : "正在读取…")
            info("待处理会话 · " + detail)
            return
        }
        let label = notifications.monitorIssue == nil ? "待处理会话" : "待处理会话（上次读取）"
        let parent = NSMenuItem(title: "\(label) · \(sessions.count)", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        let names = Dictionary(grouping: sessions, by: \.name)
        for session in sessions {
            let needsID = session.name == "未命名会话" || (names[session.name]?.count ?? 0) > 1
            let name = needsID ? "\(session.name) · \(session.id.suffix(8))" : session.name
            let reasons = session.reasons.map(\.label).joined(separator: "、")
            let row = NSMenuItem(title: "\(name)　\(reasons)", action: #selector(openPendingSession(_:)), keyEquivalent: "")
            row.target = self
            row.representedObject = session.id
            row.toolTip = session.id
            submenu.addItem(row)
        }
        parent.submenu = submenu
        menu.addItem(parent)
    }

    @objc private func openPendingSession(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let id = UUID(uuidString: raw) else { return }
        Task { await TerminalNavigator.open(id) }
    }

    private static func dateText(_ date: Date) -> String {
        let calendar = Calendar.current
        let time = DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short)
        if calendar.isDateInToday(date) { return "今天 " + time }
        if calendar.isDateInTomorrow(date) { return "明天 " + time }
        return DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short)
    }

    private func info(_ title: String, detail: String? = nil, weight: NSFont.Weight = .regular) {
        let fontSize = NSFont.menuFont(ofSize: 0).pointSize
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: fontSize, weight: weight)
        heading.textColor = .labelColor

        let row = NSStackView(views: [heading])
        row.translatesAutoresizingMaskIntoConstraints = true
        row.orientation = .vertical
        row.alignment = .leading
        row.spacing = 2
        row.edgeInsets = NSEdgeInsets(top: 4, left: 20, bottom: 4, right: 16)
        if let detail {
            let caption = NSTextField(labelWithString: detail)
            caption.font = .systemFont(ofSize: max(13, fontSize - 1))
            caption.textColor = .labelColor
            row.addArrangedSubview(caption)
        }
        row.setFrameSize(row.fittingSize)
        row.autoresizingMask = [.width]

        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.view = row
        item.setAccessibilityLabel([title, detail].compactMap { $0 }.joined(separator: "，"))
        menu.addItem(item)
    }

    @discardableResult private func action(_ title: String, _ selector: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        menu.addItem(item)
        return item
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled, .requiresApproval: try service.unregister()
            default: try service.register()
            }
            if service.status == .requiresApproval { openLoginSettings() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法更改登录项"
            alert.informativeText = "请将应用移到“应用程序”文件夹后再试。\n\(error.localizedDescription)"
            alert.runModal()
        }
        renderMenu()
    }

    @objc private func openLoginSettings() { SMAppService.openSystemSettingsLoginItems() }
    @objc private func retryNotifications() { notifications.start() }
    @objc private func openNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
    @objc private func quit() { NSApp.terminate(nil) }
}
