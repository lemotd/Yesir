import AppKit
import CoreGraphics

/// 清洁键盘：用 `CGEventTap` 在会话层拦下键盘事件并丢弃，让用户可以擦拭键盘。
///
/// 安全设计（三条独立的退出通道，任意一条可用即可脱困）：
/// 1. 遮罩上的「结束清洁模式」按钮（鼠标始终可用，除非用户主动勾选了屏蔽触控板）。
/// 2. 连按 N 次 Esc。
/// 3. 系统「强制退出」窗口 `⌘⌥Esc` 永不拦截，作为最后的逃生口。
///
/// 另外还有两条被动恢复：自动退出定时器；进程结束（退出应用或重启电脑）时 tap 随进程销毁。
///
/// 进入前有固定 3 秒倒计时，这期间按一下 Esc 就能取消。为了让这一下 Esc 不漏给
/// 前台应用，tap 在倒计时一开始就装上：倒计时阶段只截 Esc，其余按键照常放行。
///
/// 拦不住的按键（硬件/固件层，任何应用都无法拦截）：
/// 电源键 / Touch ID、Caps Lock 的指示灯状态、部分机型的 fn 亮度直通。
final class KeyboardCleaningService {

    static let shared = KeyboardCleaningService()

    static let didChangeState = Notification.Name("YesirKeyboardCleaningDidChangeState")

    private(set) var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            NotificationCenter.default.post(name: KeyboardCleaningService.didChangeState, object: nil)
        }
    }

    /// 倒计时中（还未真正屏蔽）。
    private(set) var isCountingDown = false

    /// 进入前的倒计时秒数，给用户时间松开键盘。
    ///
    /// 不做成设置项：调短了来不及松手，调长了纯粹干等，3 秒是够用的最小值。
    /// 真正需要反悔的场景由「倒计时中按 Esc 取消」覆盖，比调这个数字直接。
    static let countdownSeconds = 3

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private let overlay = CleaningOverlay()

    private var countdownTimer: Timer?
    private var autoExitTimer: Timer?
    private var remainingCountdown = 0

    private var escapePressTimes: [CFAbsoluteTime] = []
    private var blockedEventCount = 0

    private let escapeKeyCode: Int64 = 53
    private let keyCodeK: Int64 = 40
    /// NX_SYSDEFINED，媒体键 / 亮度键走这个通道。
    private let systemDefinedEventType: UInt32 = 14

    private init() {
        overlay.onExitRequested = { [weak self] in
            self?.stop(reason: "点击遮罩按钮")
        }
    }

    // MARK: - 对外接口

    func toggle() {
        if isActive || isCountingDown {
            stop(reason: "手动关闭")
        } else {
            start()
        }
    }

    func start() {
        guard !isActive, !isCountingDown else { return }

        guard PermissionManager.hasAccessibility else {
            ActivityLog.shared.log("清洁键盘需要辅助功能权限", level: .warn)
            PermissionManager.promptForAccessibility(featureName: "清洁键盘")
            return
        }

        // tap 提前到倒计时之前装：倒计时里按 Esc 要能取消，而且那一下 Esc
        // 不该漏给前台应用。NSEvent 全局监听拿不到独占权，做不到这一点。
        guard installTap() else {
            reportTapFailure()
            return
        }

        overlay.show()

        isCountingDown = true
        remainingCountdown = Self.countdownSeconds
        overlay.showCountdown(seconds: remainingCountdown)
        NotificationCenter.default.post(name: KeyboardCleaningService.didChangeState, object: nil)

        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.remainingCountdown -= 1
            if self.remainingCountdown <= 0 {
                self.countdownTimer?.invalidate()
                self.countdownTimer = nil
                self.isCountingDown = false
                self.engage()
            } else {
                self.overlay.showCountdown(seconds: self.remainingCountdown)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        countdownTimer = timer
    }

    func stop(reason: String = "") {
        let wasCountingDown = isCountingDown
        let wasActive = isActive

        countdownTimer?.invalidate()
        countdownTimer = nil
        autoExitTimer?.invalidate()
        autoExitTimer = nil
        isCountingDown = false

        disableTap()
        overlay.hide()
        escapePressTimes.removeAll()

        isActive = false
        NotificationCenter.default.post(name: KeyboardCleaningService.didChangeState, object: nil)

        let suffix = reason.isEmpty ? "" : "（\(reason)）"
        if wasActive {
            ActivityLog.shared.log("清洁模式结束，共屏蔽 \(blockedEventCount) 个按键事件\(suffix)", level: .action)
        } else if wasCountingDown {
            ActivityLog.shared.log("清洁模式已取消\(suffix)", level: .info)
        }
        blockedEventCount = 0
    }

    // MARK: - 真正开始拦截

    private func engage() {
        blockedEventCount = 0
        isActive = true
        let prefs = Preferences.shared
        overlay.showActive(
            escapeCount: prefs.keyboardCleaningEscapeCount,
            autoExitMinutes: prefs.keyboardCleaningAutoExitMinutes
        )

        if prefs.keyboardCleaningAutoExitMinutes > 0 {
            let interval = TimeInterval(prefs.keyboardCleaningAutoExitMinutes * 60)
            let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
                self?.stop(reason: "超时自动退出")
            }
            RunLoop.main.add(timer, forMode: .common)
            autoExitTimer = timer
        }

        var scope = ["键盘"]
        if prefs.keyboardCleaningBlockTrackpad { scope.append("触控板/鼠标") }
        ActivityLog.shared.log("清洁模式已开启，已屏蔽 \(scope.joined(separator: " + "))", level: .action)
    }

    /// tapCreate 失败几乎只有一个原因：辅助功能权限没真正生效。
    private func reportTapFailure() {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "无法接管键盘"
        alert.informativeText = """
        创建事件监听失败。通常是辅助功能权限没有真正生效。

        请到「系统设置 → 隐私与安全性 → 辅助功能」把 Yesir 的开关关掉再打开，然后重启 Yesir。
        """
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            PermissionManager.openAccessibilitySettings()
        }
    }

    private func installTap() -> Bool {
        var mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventMask(systemDefinedEventType))

        if Preferences.shared.keyboardCleaningBlockTrackpad {
            mask |= (1 << CGEventType.leftMouseDown.rawValue) |
                    (1 << CGEventType.leftMouseUp.rawValue) |
                    (1 << CGEventType.rightMouseDown.rawValue) |
                    (1 << CGEventType.rightMouseUp.rawValue) |
                    (1 << CGEventType.otherMouseDown.rawValue) |
                    (1 << CGEventType.otherMouseUp.rawValue) |
                    (1 << CGEventType.scrollWheel.rawValue) |
                    (1 << CGEventType.mouseMoved.rawValue) |
                    (1 << CGEventType.leftMouseDragged.rawValue) |
                    (1 << CGEventType.rightMouseDragged.rawValue)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: keyboardCleaningTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            ActivityLog.shared.log("CGEvent.tapCreate 失败", level: .error)
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        eventTap = tap
        runLoopSource = source
        return true
    }

    private func disableTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source = runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
            CFMachPortInvalidate(tap)
        }
        eventTap = nil
        runLoopSource = nil
    }

    // MARK: - 事件处理

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // 系统因为回调超时或用户输入把 tap 关了，重新启用
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
                ActivityLog.shared.log("事件监听被系统暂停，已重新启用", level: .warn)
            }
            return nil
        }

        // 倒计时阶段：只截 Esc 用来取消，其余按键照常放行
        //（用户这几秒里可能还在正常操作，不该被吞）。
        if isCountingDown {
            if type == .keyDown,
               event.getIntegerValueField(.keyboardEventKeycode) == escapeKeyCode,
               event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                DispatchQueue.main.async { [weak self] in
                    self?.stop(reason: "倒计时中按 Esc")
                }
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        guard isActive else { return Unmanaged.passUnretained(event) }

        let flags = event.flags

        if type == .keyDown || type == .keyUp {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let hasCommandOption = flags.contains(.maskCommand) && flags.contains(.maskAlternate)
            let isFirstPress = event.getIntegerValueField(.keyboardEventAutorepeat) == 0

            // 逃生通道：⌘⌥Esc（系统强制退出窗口）永不拦截
            if keyCode == escapeKeyCode, hasCommandOption {
                return Unmanaged.passUnretained(event)
            }

            // ⌥⌘K：进入清洁模式用的快捷键，退出时也该管用。
            // 全局监听在这里收不到事件（已被本 tap 吞掉），所以在 tap 内部直接处理。
            // 处理完仍然丢弃事件，避免同时触发目标应用的同名快捷键。
            if type == .keyDown, keyCode == keyCodeK, hasCommandOption, isFirstPress {
                DispatchQueue.main.async { [weak self] in
                    self?.stop(reason: "⌥⌘K")
                }
                blockedEventCount += 1
                return nil
            }

            if type == .keyDown, keyCode == escapeKeyCode, isFirstPress {
                registerEscapePress()
            }
        }

        blockedEventCount += 1
        return nil  // 丢弃事件
    }

    private func registerEscapePress() {
        let now = CFAbsoluteTimeGetCurrent()
        // 只保留 2.5 秒内的按压
        escapePressTimes = escapePressTimes.filter { now - $0 < 2.5 }
        escapePressTimes.append(now)

        let needed = Preferences.shared.keyboardCleaningEscapeCount
        if escapePressTimes.count >= needed {
            escapePressTimes.removeAll()
            DispatchQueue.main.async { [weak self] in
                self?.stop(reason: "连按 Esc")
            }
        }
    }

    // MARK: - 状态描述

    var statusDescription: String {
        if isCountingDown { return "\(remainingCountdown) 秒后生效" }
        if isActive {
            var s = "已屏蔽 \(blockedEventCount) 次按键"
            if Preferences.shared.keyboardCleaningBlockTrackpad { s += " · 含触控板" }
            return s
        }
        return "已关闭"
    }
}

/// CGEventTap 的 C 回调不能捕获上下文，通过 userInfo 传回 service 实例。
private func keyboardCleaningTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let service = Unmanaged<KeyboardCleaningService>.fromOpaque(refcon).takeUnretainedValue()
    return service.handle(type: type, event: event)
}
