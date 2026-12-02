import AppKit

@MainActor
final class ThresholdPicker: NSButton, NSPopoverDelegate {
    private(set) var value: Int
    private let popover = NSPopover()

    init(value: Int, label: String) {
        self.value = value
        super.init(frame: .zero)
        bezelStyle = .rounded
        image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)
        imagePosition = .imageTrailing
        setAccessibilityLabel(label)
        display(value)
        target = self
        action = #selector(toggleWheel)
        popover.behavior = .transient
        popover.delegate = self
    }

    required init?(coder: NSCoder) { nil }

    private func display(_ value: Int) {
        self.value = value
        title = "\(value)%"
        setAccessibilityValue(title)
    }

    @objc private func toggleWheel() {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        let wheel = ThresholdWheel(value: value, onChange: { [weak self] in self?.display($0) },
                                   onClose: { [weak self] in self?.popover.performClose(nil) })
        let controller = NSViewController()
        controller.view = wheel
        popover.contentViewController = controller
        popover.show(relativeTo: bounds, of: self, preferredEdge: .minY)
    }

    func popoverDidShow(_ notification: Notification) {
        guard let wheel = popover.contentViewController?.view else { return }
        wheel.window?.makeFirstResponder(wheel)
    }
}

/// The center row is the draft threshold. Padding lets both endpoints reach the center.
@MainActor
private final class ThresholdWheel: NSScrollView {
    private final class Rows: NSView { override var isFlipped: Bool { true } }

    private let rowHeight: CGFloat = 26
    private let range = QuotaAlerts.thresholdRange
    private let onChange: (Int) -> Void
    private let onClose: () -> Void
    private let highlight = NSBox()
    private var selectedValue: Int

    init(value: Int, onChange: @escaping (Int) -> Void, onClose: @escaping () -> Void) {
        selectedValue = value
        self.onChange = onChange
        self.onClose = onClose
        super.init(frame: NSRect(x: 0, y: 0, width: 96, height: rowHeight * 5))
        drawsBackground = false
        verticalScrollElasticity = .none
        verticalLineScroll = rowHeight
        let rows = Rows(frame: NSRect(x: 0, y: 0, width: bounds.width, height: CGFloat(range.count + 4) * rowHeight))
        highlight.boxType = .custom
        highlight.borderWidth = 0
        highlight.cornerRadius = 6
        highlight.fillColor = .quaternaryLabelColor
        rows.addSubview(highlight)
        for number in range {
            let button = NSButton(title: "\(number)%", target: self, action: #selector(choose(_:)))
            button.tag = number
            button.isBordered = false
            button.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
            button.refusesFirstResponder = true
            button.frame = rowFrame(for: number)
            rows.addSubview(button)
        }
        documentView = rows
        highlight.frame = rowFrame(for: value)
        center(value)
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(didScroll), name: NSView.boundsDidChangeNotification, object: contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(snap), name: NSScrollView.didEndLiveScrollNotification, object: self)
    }

    required init?(coder: NSCoder) { nil }

    private func rowFrame(for value: Int) -> NSRect {
        NSRect(x: 6, y: CGFloat(value - range.lowerBound + 2) * rowHeight, width: bounds.width - 12, height: rowHeight)
    }

    private func center(_ value: Int) {
        let bounded = min(range.upperBound, max(range.lowerBound, value))
        contentView.scroll(to: NSPoint(x: 0, y: CGFloat(bounded - range.lowerBound) * rowHeight))
        reflectScrolledClipView(contentView)
    }

    @objc private func didScroll() {
        let value = range.lowerBound + Int((documentVisibleRect.minY / rowHeight).rounded())
        guard range.contains(value), value != selectedValue else { return }
        selectedValue = value
        highlight.frame = rowFrame(for: value)
        onChange(value)
    }

    @objc private func snap() { center(selectedValue) }

    @objc private func choose(_ button: NSButton) {
        center(button.tag)
        onClose()
    }

    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { true }
    override func keyDown(with event: NSEvent) { interpretKeyEvents([event]) }
    override func moveUp(_ sender: Any?) { center(selectedValue - 1) }
    override func moveDown(_ sender: Any?) { center(selectedValue + 1) }
    override func insertNewline(_ sender: Any?) { onClose() }
    override func cancelOperation(_ sender: Any?) { onClose() }
}
