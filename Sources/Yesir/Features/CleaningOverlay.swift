import AppKit

/// 清洁键盘的全屏遮罩。
///
/// 遮罩层级高于 Dock、菜单栏和全屏应用，所以退出入口必须画在遮罩上面：
/// 一个鼠标可点的「结束」按钮 + 连按 Esc 的提示。
final class CleaningOverlay {

    /// 用户点击遮罩上的结束按钮。
    var onExitRequested: (() -> Void)?

    private var windows: [NSWindow] = []
    private var titleLabels: [NSTextField] = []
    private var subtitleLabels: [NSTextField] = []
    private var iconViews: [NSImageView] = []
    private var screenObserver: NSObjectProtocol?

    // MARK: - 生命周期

    func show() {
        guard windows.isEmpty else { return }
        build()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.windows.isEmpty else { return }
            let title = self.titleLabels.first?.stringValue ?? ""
            let subtitle = self.subtitleLabels.first?.stringValue ?? ""
            let symbol = self.iconViews.first?.image
            self.teardown()
            self.build()
            self.titleLabels.forEach { $0.stringValue = title }
            self.subtitleLabels.forEach { $0.stringValue = subtitle }
            if let symbol { self.iconViews.forEach { $0.image = symbol } }
        }
    }

    func hide() {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        teardown()
    }

    var isVisible: Bool { !windows.isEmpty }

    // MARK: - 文案更新

    func showCountdown(seconds: Int) {
        setSymbol("hand.raised.fill")
        setTitle("请松开键盘…  \(seconds)")
        setSubtitle("即将屏蔽所有按键\n按 Esc 取消")
    }

    func showActive(escapeCount: Int, autoExitMinutes: Int) {
        setSymbol("keyboard.badge.ellipsis")
        setTitle("清洁模式已开启")
        var hints = ["键盘已屏蔽，可以放心擦拭",
                     "连按 \(escapeCount) 次 Esc，或按 ⌥⌘K，或点击下方按钮"]
        if autoExitMinutes > 0 {
            hints.append("\(autoExitMinutes) 分钟后自动退出")
        }
        setSubtitle(hints.joined(separator: "\n"))
    }

    func updateRemaining(_ text: String?) {
        // 预留：需要时可在副标题追加剩余时间
        guard let text else { return }
        setSubtitle(text)
    }

    // MARK: - 构建

    private func build() {
        for screen in NSScreen.screens {
            let window = OverlayWindow(
                contentRect: screen.frame,
                styleMask: .borderless,
                backing: .buffered,
                defer: false
            )
            window.isOpaque = false
            window.backgroundColor = .clear
            window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            window.ignoresMouseEvents = false
            window.hasShadow = false
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false

            let root = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            root.wantsLayer = true
            root.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.88).cgColor

            let isPrimary = (screen == NSScreen.main)
            let stack = buildContent(isPrimary: isPrimary)
            stack.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.centerXAnchor.constraint(equalTo: root.centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: root.centerYAnchor),
                stack.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, multiplier: 0.8)
            ])

            window.contentView = root
            window.setFrame(screen.frame, display: true)
            window.orderFrontRegardless()
            windows.append(window)
        }
    }

    private func buildContent(isPrimary: Bool) -> NSStackView {
        let icon = NSImageView()
        icon.image = symbolImage("keyboard.badge.ellipsis", pointSize: 64)
        icon.contentTintColor = .white
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 88).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 88).isActive = true
        iconViews.append(icon)

        let title = makeLabel(size: 34, weight: .semibold, color: .white)
        title.stringValue = "清洁模式"
        titleLabels.append(title)

        let subtitle = makeLabel(size: 15, weight: .regular, color: NSColor.white.withAlphaComponent(0.72))
        subtitle.stringValue = ""
        subtitle.maximumNumberOfLines = 4
        subtitleLabels.append(subtitle)

        let stack = NSStackView(views: [icon, title, subtitle])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 16

        if isPrimary {
            let button = NSButton(title: "结束清洁模式", target: self, action: #selector(exitTapped))
            button.bezelStyle = .rounded
            button.controlSize = .large
            button.font = .systemFont(ofSize: 14, weight: .medium)
            stack.addView(button, in: .center)
            stack.setCustomSpacing(28, after: subtitle)
        }

        return stack
    }

    private func makeLabel(size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.alignment = .center
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 3
        return label
    }

    private func symbolImage(_ name: String, pointSize: CGFloat) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
    }

    private func setTitle(_ text: String) {
        titleLabels.forEach { $0.stringValue = text }
    }

    private func setSubtitle(_ text: String) {
        subtitleLabels.forEach { $0.stringValue = text }
    }

    private func setSymbol(_ name: String) {
        let image = symbolImage(name, pointSize: 64)
        iconViews.forEach { $0.image = image }
    }

    private func teardown() {
        windows.forEach { $0.orderOut(nil); $0.close() }
        windows.removeAll()
        titleLabels.removeAll()
        subtitleLabels.removeAll()
        iconViews.removeAll()
    }

    @objc private func exitTapped() {
        onExitRequested?()
    }
}

/// borderless 窗口默认不接受鼠标事件里的按钮点击焦点，这里明确拒绝成为 key window，
/// 避免抢走用户当前应用的输入焦点（清洁模式下键盘本就被屏蔽，不需要焦点）。
private final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
