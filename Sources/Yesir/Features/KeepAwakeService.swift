import Foundation
import AppKit
import IOKit
import IOKit.pwr_mgt

/// 保持亮屏。一个开关，开了下面三层一起生效（唯一的可调项是倒计时自动关闭）：
///
/// 1. `IOPMAssertion` 阻止显示器空闲睡眠（等价于 `caffeinate -d`）。
/// 2. `IOPMAssertion` 阻止系统空闲待机（等价于 `caffeinate -i`）。
/// 3. 每 25 秒调用 `IOPMAssertionDeclareUserActivity` 重置系统空闲计时器，
///    压制屏幕保护程序和"闲置后锁屏"这类由空闲时间驱动的策略。
///
/// 三层都不做成独立开关，理由一致：单独关掉任何一层，用户看到的都是
/// "开了保持亮屏但屏幕还是黑了"。第 2 层缺了整机会待机，屏幕自然跟着灭；
/// 第 3 层缺了屏保和自动锁屏照样把屏幕遮掉。三层都不移动鼠标、不合成按键，
/// 对前台操作零干扰，没有理由留给用户自己踩坑。
///
/// 无法绕过的硬限制（系统/硬件层面，任何应用都做不到）：
/// - 合上笔记本盖子（未外接显示器时）必定睡眠。
/// - 电量过低触发的强制睡眠。
/// - MDM 强制的立即锁屏（非空闲驱动）。
final class KeepAwakeService {

    static let shared = KeepAwakeService()

    static let didChangeState = Notification.Name("YesirKeepAwakeDidChangeState")

    private var displayAssertionID = IOPMAssertionID(0)
    private var systemAssertionID = IOPMAssertionID(0)
    private var userActivityAssertionID = IOPMAssertionID(0)
    private var activityTimer: Timer?
    private var wakeObserver: NSObjectProtocol?

    // 断言名会出现在 `pmset -g assertions` 里，用纯 ASCII：
    // IOKit 对非 ASCII 名称处理不可靠，中文名在 pmset 输出中会变成空字符串，
    // 用户排查"到底谁在阻止息屏"时就看不出是 Yesir 了。
    private let displayAssertionName = "Yesir - keep display awake" as CFString
    private let systemAssertionName = "Yesir - prevent system sleep" as CFString
    private let activityAssertionName = "Yesir - suppress screensaver and idle lock" as CFString

    private(set) var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            NotificationCenter.default.post(name: KeepAwakeService.didChangeState, object: nil)
        }
    }

    /// 倒计时自动关闭。
    ///
    /// 只在 `setEnabled` / `restoreFromPreferences` 这两条"用户意图"路径上起停：
    /// 唤醒后重建断言走的是 `stop` + `start`，那不是关功能，倒计时不能跟着被重置。
    private lazy var autoOff = AutoOffTimer { [weak self] in
        self?.autoOffDidExpire()
    }

    private init() {
        // 睡眠/唤醒后 assertion 可能被系统回收，唤醒时重建一次。
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isActive else { return }
            ActivityLog.shared.log("系统唤醒，重建保持亮屏断言", level: .info)
            self.stop(silent: true)
            self.start(silent: true)
        }
    }

    // MARK: - 开关

    func setEnabled(_ enabled: Bool) {
        Preferences.shared.keepAwakeEnabled = enabled
        if enabled {
            start()
            beginAutoOff()
        } else {
            autoOff.cancel()
            stop()
        }
    }

    func toggle() {
        setEnabled(!isActive)
    }

    // MARK: - 倒计时自动关闭

    /// 剩余秒数，没在计时时返回 nil。
    var autoOffRemaining: TimeInterval? { autoOff.remaining }

    /// 改倒计时档位。功能正在开着就按新档位从现在重新计时 —— 比接着原来的起点算更可预期。
    /// 值没变就什么都不做，免得关一次设置窗口就把正在跑的倒计时重置掉。
    func setAutoOffMinutes(_ minutes: Int) {
        let target = AutoOffTimer.normalized(minutes)
        guard target != Preferences.shared.keepAwakeAutoOffMinutes else { return }
        Preferences.shared.keepAwakeAutoOffMinutes = target
        guard isActive else { return }
        autoOff.start(minutes: target)
        if target > 0 {
            ActivityLog.shared.log(
                "保持亮屏将在 \(AutoOffTimer.title(forMinutes: target))后自动关闭", level: .info
            )
        } else {
            ActivityLog.shared.log("保持亮屏已取消倒计时", level: .info)
        }
    }

    /// 按当前配置（重新）开始计时。
    private func beginAutoOff(announce: Bool = true) {
        let minutes = Preferences.shared.keepAwakeAutoOffMinutes
        autoOff.start(minutes: minutes)
        guard announce, minutes > 0 else { return }
        ActivityLog.shared.log(
            "保持亮屏将在 \(AutoOffTimer.title(forMinutes: minutes))后自动关闭", level: .info
        )
    }

    /// 倒计时到点 = 用户自己把开关关掉，配置也跟着写回 false，下次启动不会又开起来。
    private func autoOffDidExpire() {
        guard isActive else { return }
        Preferences.shared.keepAwakeEnabled = false
        stop(silent: true)
        ActivityLog.shared.log("保持亮屏倒计时结束，已自动关闭", level: .action)
    }

    // MARK: - 内部

    private func start(silent: Bool = false) {
        stop(silent: true)

        var parts: [String] = []

        // 1. 阻止显示器睡眠
        let displayResult = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            displayAssertionName,
            &displayAssertionID
        )
        if displayResult == kIOReturnSuccess {
            parts.append("屏幕常亮")
        } else {
            displayAssertionID = IOPMAssertionID(0)
            ActivityLog.shared.log("创建显示器断言失败（code \(displayResult)）", level: .error)
        }

        // 2. 阻止系统待机
        let systemResult = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            systemAssertionName,
            &systemAssertionID
        )
        if systemResult == kIOReturnSuccess {
            parts.append("系统不待机")
        } else {
            systemAssertionID = IOPMAssertionID(0)
            ActivityLog.shared.log("创建系统待机断言失败（code \(systemResult)）", level: .error)
        }

        // 3. 周期性上报用户活动，压制屏保与空闲锁屏。
        // 只靠上面两个 IOPMAssertion 的话，屏保和"闲置后锁屏"仍然会照常触发。
        declareUserActivity()
        let timer = Timer(timeInterval: 25, repeats: true) { [weak self] _ in
            self?.declareUserActivity()
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        activityTimer = timer
        parts.append("压制屏保锁屏")

        isActive = !parts.isEmpty || displayAssertionID != 0
        if !silent {
            ActivityLog.shared.log("保持亮屏已开启（\(parts.joined(separator: " + "))）", level: .action)
        }
    }

    private func stop(silent: Bool = false) {
        activityTimer?.invalidate()
        activityTimer = nil

        if displayAssertionID != 0 {
            IOPMAssertionRelease(displayAssertionID)
            displayAssertionID = IOPMAssertionID(0)
        }
        if systemAssertionID != 0 {
            IOPMAssertionRelease(systemAssertionID)
            systemAssertionID = IOPMAssertionID(0)
        }
        if userActivityAssertionID != 0 {
            IOPMAssertionRelease(userActivityAssertionID)
            userActivityAssertionID = IOPMAssertionID(0)
        }

        isActive = false
        if !silent {
            ActivityLog.shared.log("保持亮屏已关闭", level: .info)
        }
    }

    /// 告诉电源管理"用户刚刚活动过"，重置空闲计时器。
    /// 这条路径能压制屏保与空闲锁屏，且不会移动鼠标、不干扰用户操作。
    ///
    /// 传入已有的 assertion id 让系统就地续期（首次传 0 表示新建）。
    /// 每次都传 0 会不停创建新断言，白白增加系统开销。
    private func declareUserActivity() {
        let result = IOPMAssertionDeclareUserActivity(
            activityAssertionName,
            kIOPMUserActiveLocal,
            &userActivityAssertionID
        )
        if result != kIOReturnSuccess {
            userActivityAssertionID = IOPMAssertionID(0)
            ActivityLog.shared.log("上报用户活动失败（code \(result)）", level: .warn)
        }
    }

    // MARK: - 状态描述

    /// 供菜单展示的当前生效项。
    var statusDescription: String {
        guard isActive else { return "已关闭" }
        var parts = ["屏幕常亮"]
        if systemAssertionID != 0 { parts.append("系统不待机") }
        if activityTimer != nil { parts.append("屏保锁屏已压制") }
        return parts.joined(separator: " · ")
    }

    /// 恢复上次的开关状态（启动时调用）。
    func restoreFromPreferences() {
        guard Preferences.shared.keepAwakeEnabled else { return }
        start()
        // 倒计时是本次开启期间的事，重启后从头算一遍，不去续上次那个截止点
        beginAutoOff()
    }
}
