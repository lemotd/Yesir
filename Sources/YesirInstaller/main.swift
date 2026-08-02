import AppKit

// 和主程序一样手动搭 NSApplication：SPM 可执行目标没有 storyboard 那套启动流程。
// 安装器要显示窗口，所以是 .regular 而不是主程序的 .accessory。
let app = NSApplication.shared
let delegate = InstallerAppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
