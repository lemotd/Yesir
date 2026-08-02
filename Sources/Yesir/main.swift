import AppKit

// SPM 可执行目标没有 @main 的 storyboard 流程，手动搭起 NSApplication。
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
