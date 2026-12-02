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
    let pickers = periods.map { ThresholdPicker(value: quotaAlerts.threshold(for: $0), label: $0.title + "提醒阈值") }
    let quotaRows: [NSView] = zip(periods, pickers).map { period, picker in
        picker.widthAnchor.constraint(equalToConstant: 82).isActive = true
        return NSStackView(views: [NSTextField(labelWithString: period.title), NSView(), picker])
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
    panel.initialFirstResponder = pickers.first
    panel.defaultButtonCell = save.cell as? NSButtonCell
    panel.center()
    NSApp.activate(ignoringOtherApps: true)
    defer { panel.orderOut(nil) }

    while NSApp.runModal(for: panel) == .OK {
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
                errorLabel.stringValue = "无法更改登录项。请将应用放在「应用程序」文件夹后重试。\n" + error.localizedDescription
                errorLabel.isHidden = false
                panel.setContentSize(form.fittingSize)
                continue
            }
        }
        for (period, picker) in zip(periods, pickers) { quotaAlerts.setThreshold(picker.value, for: period) }
        for (kind, button) in zip(kinds, checkboxes) {
            preferences.setEnabled(button.state == .on, for: kind)
        }
        return true
    }
    return false
}
