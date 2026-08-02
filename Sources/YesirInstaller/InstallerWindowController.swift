import AppKit

/// 安装器窗口：正中一个 logo 加软件标题，下面一条进度条。
/// 装完自动启动 Yesir 并退出自己。
final class InstallerWindowController: NSObject, NSWindowDelegate {

    private let engine = InstallEngine()

    private var window: NSWindow!
    private let logoView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: InstallEngine.appName)
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let versionLabel = NSTextField(labelWithString: "")
    private let progressBar = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: "")
    private let retryButton = NSButton()

    /// 进度条平滑推进：目标值是跳变的，显示值按帧往目标逼近，
    /// 免得进度条一格一格地蹦。
    private var displayedProgress: Double = 0
    private var targetProgress: Double = 0
    private var ticker: Timer?

    private var isInstalling = false

    // MARK: - 窗口

    func show() {
        buildWindow()
        window.center()
        window.makeKeyAndOrderFront(nil)
        startTicker()
    }

    private func buildWindow() {
        let frame = NSRect(origin: .zero, size: InstallerTheme.windowSize)
        window = NSWindow(contentRect: frame,
                          styleMask: [.titled, .closable, .fullSizeContentView],
                          backing: .buffered,
                          defer: false)
        window.title = "安装 \(InstallEngine.appName)"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.delegate = self

        let glass = NSVisualEffectView(frame: frame)
        glass.material = .underWindowBackground
        glass.blendingMode = .behindWindow
        glass.state = .active
        window.contentView = glass

        let backdrop = InstallerBackdropView(frame: frame)
        backdrop.autoresizingMask = [.width, .height]
        glass.addSubview(backdrop)

        // 先入树再激活约束。反过来做的话，stack 和 glass 还没有共同祖先，
        // NSLayoutConstraint.activate 会直接抛异常。
        let stack = buildContentStack()
        glass.addSubview(stack)
        activateConstraints(for: stack, in: glass)
    }

    private func buildContentStack() -> NSStackView {
        configureLogo()
        configureLabels()
        configureProgressBar()
        configureRetryButton()

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false

        stack.addArrangedSubview(logoView)
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(subtitleLabel)
        stack.addArrangedSubview(versionLabel)
        stack.addArrangedSubview(progressBar)
        stack.addArrangedSubview(statusLabel)
        stack.addArrangedSubview(retryButton)

        stack.setCustomSpacing(20, after: logoView)
        stack.setCustomSpacing(7, after: titleLabel)
        stack.setCustomSpacing(6, after: subtitleLabel)
        stack.setCustomSpacing(32, after: versionLabel)
        stack.setCustomSpacing(16, after: progressBar)
        stack.setCustomSpacing(18, after: statusLabel)

        return stack
    }

    private func activateConstraints(for stack: NSStackView, in container: NSView) {
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            logoView.widthAnchor.constraint(equalToConstant: InstallerTheme.logoSide),
            logoView.heightAnchor.constraint(equalToConstant: InstallerTheme.logoSide),
            progressBar.widthAnchor.constraint(equalToConstant: InstallerTheme.progressWidth),
            statusLabel.widthAnchor.constraint(equalToConstant: InstallerTheme.progressWidth + 60)
        ])
    }

    private func configureLogo() {
        logoView.image = loadLogo()
        logoView.imageScaling = .scaleProportionallyUpOrDown
        // 图标下方一点柔光，让它从毛玻璃背景里浮起来
        logoView.wantsLayer = true
        logoView.layer?.shadowColor = InstallerTheme.brandStart.cgColor
        logoView.layer?.shadowOpacity = 0.35
        logoView.layer?.shadowRadius = 22
        logoView.layer?.shadowOffset = CGSize(width: 0, height: -6)
    }

    private func loadLogo() -> NSImage? {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        // 拿不到资源就退回自己的应用图标，两者本来就是同一张
        return NSApp.applicationIconImage
    }

    private func configureLabels() {
        titleLabel.font = .systemFont(ofSize: 32, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.alignment = .center

        // 不写「状态栏工具」：那个说法会被读成"用来管理状态栏的工具"。
        subtitleLabel.stringValue = "macOS 一步开关"
        subtitleLabel.font = .systemFont(ofSize: 13, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.alignment = .center

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        versionLabel.stringValue = "版本 \(version)"
        versionLabel.font = .systemFont(ofSize: 11, weight: .regular)
        versionLabel.textColor = .tertiaryLabelColor
        versionLabel.alignment = .center

        statusLabel.stringValue = "准备安装…"
        statusLabel.font = .systemFont(ofSize: 12, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .center
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.maximumNumberOfLines = 1
    }

    private func configureProgressBar() {
        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.controlSize = .small
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.doubleValue = 0
        progressBar.usesThreadedAnimation = false
    }

    private func configureRetryButton() {
        retryButton.title = "重试"
        retryButton.bezelStyle = .rounded
        retryButton.target = self
        retryButton.action = #selector(retryTapped)
        retryButton.isHidden = true
    }

    // MARK: - 安装

    /// 让窗口先露个脸再开工，不然进度条一闪就满了。
    func startAfterDelay(_ delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.startInstall()
        }
    }

    @objc private func retryTapped() {
        retryButton.isHidden = true
        displayedProgress = 0
        targetProgress = 0
        progressBar.doubleValue = 0
        startInstall()
    }

    private func startInstall() {
        guard !isInstalling else { return }
        isInstalling = true
        statusLabel.textColor = .secondaryLabelColor

        engine.install(progress: { [weak self] value, text in
            self?.update(progress: value, status: text)
        }, completion: { [weak self] result in
            guard let self else { return }
            self.isInstalling = false
            switch result {
            case .success(let url):
                self.finish(installedAt: url)
            case .failure(let error):
                self.fail(with: error)
            }
        })
    }

    private func finish(installedAt url: URL) {
        update(progress: 1.0, status: "安装完成，正在启动 \(InstallEngine.appName)…")

        // 等进度条动画走到头再启动，视觉上才连得上
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
                DispatchQueue.main.async {
                    if let error {
                        self.statusLabel.stringValue = "已安装，但没能自动启动：\(error.localizedDescription)"
                        self.statusLabel.textColor = .systemOrange
                        self.retryButton.title = "打开「应用程序」文件夹"
                        self.retryButton.action = #selector(self.revealInFinder)
                        self.retryButton.isHidden = false
                        return
                    }
                    // 主程序起来了，安装器可以走了
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                        NSApp.terminate(nil)
                    }
                }
            }
        }
    }

    @objc private func revealInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([InstallEngine.destinationURL])
    }

    private func fail(with error: Error) {
        statusLabel.stringValue = "安装未完成"
        statusLabel.textColor = .systemRed
        retryButton.title = "重试"
        retryButton.action = #selector(retryTapped)
        retryButton.isHidden = false

        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "安装失败"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "好")
        alert.beginSheetModal(for: window, completionHandler: nil)
    }

    // MARK: - 进度条平滑

    private func update(progress: Double, status: String) {
        targetProgress = max(targetProgress, min(progress, 1.0))
        statusLabel.stringValue = status
    }

    private func startTicker() {
        ticker?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        // .common 模式：拖窗口或弹 sheet 时进度条也继续动
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func tick() {
        let gap = targetProgress - displayedProgress
        guard abs(gap) > 0.0005 else {
            if displayedProgress != targetProgress {
                displayedProgress = targetProgress
                progressBar.doubleValue = displayedProgress
            }
            return
        }
        displayedProgress += gap * 0.14
        progressBar.doubleValue = displayedProgress
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard isInstalling else { return true }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "正在安装中"
        alert.informativeText = "现在退出可能留下装了一半的 \(InstallEngine.appName)。确定要退出吗？"
        alert.addButton(withTitle: "继续安装")
        alert.addButton(withTitle: "退出")
        if alert.runModal() == .alertSecondButtonReturn {
            NSApp.terminate(nil)
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        ticker?.invalidate()
        ticker = nil
        NSApp.terminate(nil)
    }
}
