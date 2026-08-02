import AppKit

final class InstallerAppDelegate: NSObject, NSApplicationDelegate {

    private var controller: InstallerWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = InstallerWindowController()
        self.controller = controller
        controller.show()
        NSApp.activate(ignoringOtherApps: true)
        // 留 0.6 秒让窗口淡入，用户能看清 logo 和标题再开始跑进度
        controller.startAfterDelay(0.6)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
}
