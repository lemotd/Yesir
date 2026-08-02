import AppKit
import ApplicationServices
import CoreGraphics

/// 系统权限检查与引导。
///
/// - 辅助功能（Accessibility）：AX 读取 / 点击按钮、拦截键盘事件都需要。
/// - 屏幕录制（Screen Recording）：仅 OCR 引擎需要。
enum PermissionManager {

    // MARK: - 辅助功能

    /// 当前进程是否已获得辅助功能授权。
    static var hasAccessibility: Bool {
        AXIsProcessTrusted()
    }

    /// 检查并弹出系统授权提示（只在未授权时弹）。
    @discardableResult
    static func requestAccessibility(prompt: Bool = true) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    static func openAccessibilitySettings() {
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    // MARK: - 屏幕录制

    static var hasScreenRecording: Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    static func requestScreenRecording() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        return CGRequestScreenCaptureAccess()
    }

    static func openScreenRecordingSettings() {
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    // MARK: - 输入监控（部分系统版本上 CGEventTap 会单独要求）

    static func openInputMonitoringSettings() {
        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
    }

    // MARK: - 引导弹窗

    /// 缺少辅助功能权限时的引导。返回 true 表示用户已去设置页。
    @discardableResult
    static func promptForAccessibility(featureName: String) -> Bool {
        // 先触发一次系统原生提示，让 Yesir 出现在权限列表里
        requestAccessibility(prompt: true)

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "「\(featureName)」需要辅助功能权限"
        alert.informativeText = """
        请在「系统设置 → 隐私与安全性 → 辅助功能」中找到 Yesir 并打开开关。

        如果列表里已有 Yesir 但仍不生效，请先把开关关掉再打开，或用「-」移除后重新添加。
        """
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            openAccessibilitySettings()
            return true
        }
        return false
    }

    @discardableResult
    static func promptForScreenRecording() -> Bool {
        requestScreenRecording()

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "OCR 引擎需要屏幕录制权限"
        alert.informativeText = """
        请在「系统设置 → 隐私与安全性 → 屏幕录制」中允许 Yesir。

        授权后需要重启 Yesir 才会生效。
        """
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            openScreenRecordingSettings()
            return true
        }
        return false
    }

    private static func openSettings(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        NSWorkspace.shared.open(url)
    }
}
