import AppKit
import ServiceManagement

@MainActor
private final class SettingsPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    @objc func save(_ sender: Any?) { NSApp.stopModal(withCode: .OK) }
    override func cancelOperation(_ sender: Any?) { NSApp.stopModal(withCode: .cancel) }
    override func performClose(_ sender: Any?) { cancelOperation(sender) }
}

@MainActor
private func settingsBackground(for form: NSView) -> NSView {
    let effect = NSVisualEffectView(frame: form.frame)
    effect.material = .popover
    effect.blendingMode = .behindWindow
    effect.state = .active
    effect.wantsLayer = true
    effect.layer?.cornerRadius = 24
    effect.layer?.masksToBounds = true
    effect.addSubview(form)
    return effect
}

@MainActor
private func column(_ rows: [NSView], spacing: CGFloat, insets: NSEdgeInsets = .init()) -> NSStackView {
    let stack = NSStackView(views: rows)
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = spacing
    stack.edgeInsets = insets
    for row in rows {
        row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -insets.left - insets.right).isActive = true
    }
    return stack
}

@MainActor
private func settingsSection(_ title: String, rows: [NSView]) -> NSStackView {
    let heading = NSTextField(labelWithString: title)
    heading.font = .systemFont(ofSize: 14, weight: .semibold)
    return column([heading] + rows, spacing: 8)
}

/// Applies the settings together when the user chooses Save.
@MainActor
func editSettings(quotaAlerts: QuotaAlerts, preferences: NotificationPreferences) -> Bool {
    let title = NSTextField(labelWithString: "设置")
    title.font = .systemFont(ofSize: 24, weight: .semibold)

    let periods = QuotaPeriod.allCases
    let fields = periods.map { NSTextField(string: String(quotaAlerts.threshold(for: $0))) }
    let quotaRows: [NSView] = zip(periods, fields).map { period, field in
        field.setAccessibilityLabel(period.title + "提醒阈值（百分比）")
        field.alignment = .right
        field.widthAnchor.constraint(equalToConstant: 52).isActive = true
        let unit = NSTextField(labelWithString: "%")
        unit.textColor = .secondaryLabelColor
        let row = NSStackView(views: [NSTextField(labelWithString: period.title), NSView(), field, unit])
        row.spacing = 6
        return row
    }

    let kinds = NotificationKind.allCases
    let checkboxes = kinds.map { kind in
        let button = NSButton(checkboxWithTitle: kind.label, target: nil, action: nil)
        button.state = preferences.isEnabled(kind) ? .on : .off
        return button
    }
    let typeRows: [NSView] = stride(from: 0, to: checkboxes.count, by: 2).map { first in
        let row = NSStackView(views: Array(checkboxes[first..<min(first + 2, checkboxes.count)]))
        row.distribution = .fillEqually
        row.spacing = 16
        return row
    }

    let loginService = SMAppService.mainApp
    let loginStatus = loginService.status
    let loginWasRequested = loginStatus == .enabled || loginStatus == .requiresApproval
    let login = NSButton(checkboxWithTitle: "登录时启动", target: nil, action: nil)
    login.state = loginWasRequested ? .on : .off
    var startupRows: [NSView] = [login]
    if loginStatus == .requiresApproval {
        startupRows.append(NSButton(title: "在系统设置中允许登录项…", target: SMAppService.self,
                                    action: #selector(SMAppService.openSystemSettingsLoginItems)))
    }

    let panel = SettingsPanel(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
    panel.title = title.stringValue
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.isMovableByWindowBackground = true
    panel.isReleasedWhenClosed = false

    let cancel = NSButton(title: "取消", target: panel, action: #selector(SettingsPanel.cancelOperation(_:)))
    cancel.keyEquivalent = "\u{1b}"
    let save = NSButton(title: "保存", target: panel, action: #selector(SettingsPanel.save(_:)))
    save.keyEquivalent = "\r"
    for button in [cancel, save] { button.widthAnchor.constraint(equalToConstant: 110).isActive = true }
    let actions = NSStackView()
    actions.setViews([cancel, save], in: .center)
    actions.spacing = 8

    let errorLabel = NSTextField(wrappingLabelWithString: "")
    errorLabel.textColor = .systemRed
    errorLabel.isHidden = true
    let form = column([
        title,
        settingsSection("低额度阈值", rows: quotaRows),
        settingsSection("通知类型", rows: typeRows),
        settingsSection("启动", rows: startupRows),
        errorLabel,
        actions
    ], spacing: 18, insets: NSEdgeInsets(top: 20, left: 24, bottom: 16, right: 24))
    form.widthAnchor.constraint(equalToConstant: 526).isActive = true
    form.setFrameSize(form.fittingSize)
    form.autoresizingMask = [.width, .height]
    panel.setContentSize(form.frame.size)
    panel.contentView = settingsBackground(for: form)
    panel.initialFirstResponder = fields.first
    panel.defaultButtonCell = save.cell as? NSButtonCell
    panel.center()
    NSApp.activate(ignoringOtherApps: true)
    defer { panel.orderOut(nil) }

    func showError(_ message: String) {
        errorLabel.stringValue = message
        errorLabel.isHidden = false
        panel.setContentSize(form.fittingSize)
    }

    while NSApp.runModal(for: panel) == .OK {
        let values = fields.map { Int($0.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1 }
        if let invalid = values.firstIndex(where: { !(0...99).contains($0) }) {
            showError("请输入 0 到 99 的整数。0 表示关闭该周期。")
            panel.makeFirstResponder(fields[invalid])
            fields[invalid].selectText(nil)
            continue
        }
        let wantsLogin = login.state == .on
        if wantsLogin != loginWasRequested {
            let current = loginService.status
            let requested = current == .enabled || current == .requiresApproval
            do {
                if wantsLogin && !requested { try loginService.register() }
                if !wantsLogin && requested { try loginService.unregister() }
                if wantsLogin && loginService.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            } catch {
                showError("无法更改登录项。请将应用放在「应用程序」文件夹后重试。\n" + error.localizedDescription)
                continue
            }
        }
        for (period, value) in zip(periods, values) { quotaAlerts.setThreshold(value, for: period) }
        for (kind, button) in zip(kinds, checkboxes) {
            preferences.setEnabled(button.state == .on, for: kind)
        }
        return true
    }
    return false
}
