import AppKit
import SwiftUI

/// 状态栏图标 + 快捷面板。
///
/// 左键弹出 `QuickPanelView`（图标 + 文字 + 开关的一列列表），
/// 右键给一个只有次要入口的精简菜单。
final class StatusBarController: NSObject, NSPopoverDelegate {

    private let statusItem: NSStatusItem
    private let panel = NSPopover()
    private let model = QuickPanelModel()
    private var settingsWindow: SettingsWindowController?
    private var observers: [NSObjectProtocol] = []

    /// 面板最近一次关闭的时间。点状态栏图标时，transient popover 可能已经
    /// 被这一次点击自己关掉了，不加判断就会立刻又弹出来。
    private var lastCloseAt: Date?

    private let autoAllow = AutoAllowService.shared
    private let keepAwake = KeepAwakeService.shared
    private let cleaning = KeyboardCleaningService.shared

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        let hosting = NSHostingController(rootView: QuickPanelView(model: model))
        // 面板高度会随着"最近动作"的出现而变，交给 SwiftUI 自己算
        hosting.sizingOptions = [.preferredContentSize]
        panel.contentViewController = hosting
        panel.behavior = .transient
        panel.animates = false
        panel.delegate = self

        model.onOpenSettings = { [weak self] in
            self?.closePanel()
            self?.openSettings()
        }
        model.onQuit = { NSApp.terminate(nil) }
        model.onRequestClose = { [weak self] in self?.closePanel() }

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked)
            _ = button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        updateIcon()

        for name in [AutoAllowService.didChangeState,
                     KeepAwakeService.didChangeState,
                     KeyboardCleaningService.didChangeState] {
            let token = NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                self?.updateIcon()
            }
            observers.append(token)
        }
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    // MARK: - 图标

    /// 状态栏图标固定占这么大。
    ///
    /// SF Symbol 的描边和实心变体原生尺寸并不一致（hand.thumbsup 是 18×19，
    /// hand.thumbsup.fill 是 17.5×18）。直接换图会改变状态栏按钮的 frame，
    /// 而 popover 就挂在这个按钮上，锚点跟着变，已经打开的面板会挪一下 ——
    /// 用户看到的就是「开个开关，菜单跳一下」。
    /// 两个变体都画进同一块画布，切换时按钮尺寸恒定，面板就不会动。
    private static let iconSize = NSSize(width: 18, height: 19)

    private var iconCache: [String: NSImage] = [:]

    private func icon(_ symbolName: String) -> NSImage? {
        if let cached = iconCache[symbolName] { return cached }

        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Yesir")?
            .withSymbolConfiguration(config) else { return nil }

        let size = Self.iconSize
        // 偏移不取整：让两个变体的视觉中心精确重合，切换时连图形本身都不会位移。
        // drawingHandler 版 NSImage 是矢量的，按需重绘，不会因为固定尺寸而失真。
        let canvas = NSImage(size: size, flipped: false) { _ in
            symbol.draw(
                at: NSPoint(
                    x: (size.width - symbol.size.width) / 2,
                    y: (size.height - symbol.size.height) / 2
                ),
                from: .zero,
                operation: .sourceOver,
                fraction: 1
            )
            return true
        }
        canvas.isTemplate = true
        iconCache[symbolName] = canvas
        return canvas
    }

    private func updateIcon() {
        guard let button = statusItem.button else { return }

        // 不按功能区分形状：状态栏只需要回答"Yesir 在不在干活"。
        // 任一功能生效就是实心大拇指，全部关闭才是描边。
        // 具体开了哪几项交给 toolTip 和面板去说明。
        let isWorking = cleaning.isActive
            || cleaning.isCountingDown
            || autoAllow.isActive
            || keepAwake.isActive
        let symbolName = isWorking ? "hand.thumbsup.fill" : "hand.thumbsup"

        button.image = icon(symbolName)

        var active: [String] = []
        if autoAllow.isActive { active.append("自动同意 AI 授权") }
        if keepAwake.isActive { active.append("保持亮屏") }
        if cleaning.isActive { active.append("清洁模式") }
        button.toolTip = active.isEmpty ? "Yesir · 全部关闭" : "Yesir · " + active.joined(separator: " / ")
    }

    // MARK: - 点击

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        let flags = event?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
        if event?.type == .rightMouseUp || flags.contains(.control) {
            showContextMenu()
        } else {
            togglePanel()
        }
    }

    private func togglePanel() {
        if panel.isShown {
            closePanel()
            return
        }
        // 刚刚才关（就是这次点击关的），不要马上重开
        if let lastCloseAt, Date().timeIntervalSince(lastCloseAt) < 0.25 {
            self.lastCloseAt = nil
            return
        }
        showPanel()
    }

    private func showPanel() {
        guard let button = statusItem.button else { return }
        model.panelDidOpen()
        panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // 不切换应用激活状态，只让面板成为 key window，
        // 这样 hover / 开关的高亮表现正常。
        panel.contentViewController?.view.window?.makeKey()
    }

    private func closePanel() {
        guard panel.isShown else { return }
        panel.performClose(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        lastCloseAt = Date()
        model.panelDidClose()
    }

    // MARK: - 右键菜单

    /// 面板里放不下、也不该常驻的次要入口。
    private func showContextMenu() {
        closePanel()

        let menu = NSMenu()
        menu.addItem(menuItem("设置…", #selector(openSettings), key: ","))
        menu.addItem(.separator())
        menu.addItem(header("权限"))
        menu.addItem(menuItem(
            "辅助功能：\(PermissionManager.hasAccessibility ? "已授权" : "未授权")",
            #selector(openAccessibility)
        ))
        menu.addItem(menuItem(
            "屏幕录制：\(PermissionManager.hasScreenRecording ? "已授权" : "未授权")",
            #selector(openScreenRecording)
        ))
        menu.addItem(.separator())
        menu.addItem(menuItem("退出 Yesir", #selector(quit), key: "q"))

        // NSStatusItem 只有挂了 menu 才会自己弹，用完立刻摘掉，
        // 否则左键也会变成弹菜单。performClick 是模态的，返回时菜单已经关了。
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func menuItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func header(_ text: String) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.attributedTitle = NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
        return item
    }

    // MARK: - 动作

    @objc private func openAccessibility() {
        PermissionManager.openAccessibilitySettings()
    }

    @objc private func openScreenRecording() {
        // 同上：先请求一次，Yesir 才会出现在录屏权限列表里
        PermissionManager.requestScreenRecording()
        PermissionManager.openScreenRecordingSettings()
    }

    @objc private func openSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController()
        }
        settingsWindow?.show()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
