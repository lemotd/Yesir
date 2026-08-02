import AppKit
import SwiftUI

/// 设置窗口。状态栏应用平时没有窗口，打开设置时临时切到普通应用以便获得焦点。
final class SettingsWindowController: NSObject, NSWindowDelegate {

    private var window: NSWindow?
    private var model = SettingsModel()

    func show() {
        if let window {
            activate(window)
            return
        }

        // 每次打开都从当前配置重新读一遍
        model = SettingsModel()

        let hosting = NSHostingController(rootView: SettingsView(model: model) { [weak self] in
            self?.close()
        })

        let win = NSWindow(contentViewController: hosting)
        win.title = "Yesir 设置"
        // 不用 fullSizeContentView：左侧分类列表会钻到标题栏底下，还得靠顶部留白去补。
        win.styleMask = [.titled, .closable]
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        window = win
        activate(win)
    }

    private func activate(_ window: NSWindow) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        model.save()
        window?.orderOut(nil)
        window = nil
        // 回到纯状态栏形态
        NSApp.setActivationPolicy(.accessory)
    }

    func windowWillClose(_ notification: Notification) {
        // 直接点红叉关闭时也保存
        model.save()
        window = nil
        NSApp.setActivationPolicy(.accessory)
    }
}
