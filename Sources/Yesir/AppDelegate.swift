import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusBar: StatusBarController?
    private var hotKeyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ensureSingleInstance() else { return }

        NSApp.setActivationPolicy(.accessory)
        statusBar = StatusBarController()
        ActivityLog.shared.log("Yesir 已启动", level: .info)

        // 保持亮屏和自动同意 AI 授权恢复上次状态；清洁模式故意不恢复
        // （用户要的就是"重启后自动恢复键盘"）
        KeepAwakeService.shared.restoreFromPreferences()
        AutoAllowService.shared.restoreFromPreferences()

        installHotKeyMonitor()
        showFirstRunGuideIfNeeded()

        // 后台静默查有没有新版本。查到了不弹窗，只在面板和设置里点个红点。
        UpdateService.shared.startBackgroundChecks()
    }

    func applicationWillTerminate(_ notification: Notification) {
        // 退出前必须放开键盘，否则用户会以为键盘坏了
        KeyboardCleaningService.shared.stop(reason: "应用退出")
        AutoAllowService.shared.stop()
        if let hotKeyMonitor {
            NSEvent.removeMonitor(hotKeyMonitor)
        }
        ActivityLog.shared.log("Yesir 已退出", level: .info)
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // MARK: - 单实例

    private func ensureSingleInstance() -> Bool {
        let myID = Bundle.main.bundleIdentifier ?? "com.yesir.statusbar"
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: myID)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        guard others.isEmpty else {
            // 已经有一个在跑，唤起它并退出自己
            others.first?.activate()
            NSApp.terminate(nil)
            return false
        }
        return true
    }

    // MARK: - 全局热键 ⌥⌘K

    /// 状态栏应用不是前台应用，菜单项的 keyEquivalent 不会生效，需要全局监听。
    /// 这里只监听不拦截，所以对其他应用无影响。
    private func installHotKeyMonitor() {
        hotKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { event in
            let required: NSEvent.ModifierFlags = [.command, .option]
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags == required else { return }
            guard event.keyCode == 40 else { return }  // k
            DispatchQueue.main.async {
                KeyboardCleaningService.shared.toggle()
            }
        }
    }

    // MARK: - 首次运行引导

    private func showFirstRunGuideIfNeeded() {
        let key = "app.didShowFirstRunGuide"
        let defaults = UserDefaults.standard
        let alreadyShown = defaults.bool(forKey: key)

        // 已经有权限而且看过引导，就不打扰
        if alreadyShown && PermissionManager.hasAccessibility { return }
        if PermissionManager.hasAccessibility && !alreadyShown {
            defaults.set(true, forKey: key)
            return
        }

        defaults.set(true, forKey: key)

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Yesir 需要辅助功能权限"
        alert.informativeText = """
        三个功能里有两个依赖它：

        · 自动同意 AI 授权 —— 读取并点击其他应用的确认按钮
        · 清洁键盘 —— 临时拦截键盘事件

        「保持亮屏」不需要任何权限，现在就能用。

        请在「系统设置 → 隐私与安全性 → 辅助功能」里打开 Yesir 的开关，然后重启 Yesir。
        """
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            PermissionManager.requestAccessibility(prompt: true)
            PermissionManager.openAccessibilitySettings()
        }
    }
}
