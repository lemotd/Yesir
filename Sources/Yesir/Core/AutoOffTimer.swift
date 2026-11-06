import AppKit
import Foundation

/// 功能开启后的「倒计时自动关闭」，由「自动同意 AI 授权」和「保持亮屏」共用。
///
/// 截止点记成墙上时间（`Date`），不让 Timer 自己数秒：系统睡眠期间 Timer 不推进，
/// 合盖一小时回来，用户选的「1 小时后自动关闭」应该已经到点，而不是再等一小时。
/// 所以唤醒后拿截止点重新校验一次：已经过了就立刻触发，没过就按剩下的时间重排。
///
/// 到点执行的动作就是"关掉这个功能"，和用户自己去点开关等价 —— 包括把开关状态写回
/// 配置，这样下次启动不会又自动开起来。
final class AutoOffTimer {

    /// 可选档位（分钟），0 表示不自动关闭、一直开着。
    ///
    /// 固定档位而不是任意分钟数：快捷面板上一行胶囊点一下就选完，比滑块快得多，
    /// 也省掉"存着 37 分钟、面板上却没有这一档"的尴尬。
    static let options = [0, 15, 30, 60, 120]

    private let onExpire: () -> Void

    private var timer: Timer?
    private var deadline: Date?
    private var wakeObserver: NSObjectProtocol?

    init(onExpire: @escaping () -> Void) {
        self.onExpire = onExpire
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.revalidate()
        }
    }

    deinit {
        timer?.invalidate()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    // MARK: - 状态

    /// 剩余秒数，没在计时时返回 nil。界面靠它既判断"在不在倒计时"也显示读数。
    var remaining: TimeInterval? {
        guard let deadline else { return nil }
        return max(deadline.timeIntervalSinceNow, 0)
    }

    // MARK: - 开关

    /// 按给定分钟数从现在开始（重新）计时。传 0 等于取消。
    func start(minutes: Int) {
        cancel()
        guard minutes > 0 else { return }
        let target = Date().addingTimeInterval(TimeInterval(minutes) * 60)
        deadline = target
        schedule(after: target.timeIntervalSinceNow)
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        deadline = nil
    }

    // MARK: - 内部

    private func schedule(after interval: TimeInterval) {
        timer?.invalidate()
        let t = Timer(timeInterval: max(interval, 0.1), repeats: false) { [weak self] _ in
            self?.fire()
        }
        // 差几秒无所谓，留出让系统合并定时器的余地
        t.tolerance = 1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func fire() {
        guard deadline != nil else { return }
        cancel()
        onExpire()
    }

    private func revalidate() {
        guard let deadline else { return }
        let left = deadline.timeIntervalSinceNow
        if left <= 0 {
            fire()
        } else {
            schedule(after: left)
        }
    }

    // MARK: - 文案

    /// 活动日志里的完整写法（"将在 1 小时后自动关闭"）。
    static func title(forMinutes minutes: Int) -> String {
        switch minutes {
        case 0: return "不自动关闭"
        case let m where m % 60 == 0: return "\(m / 60) 小时"
        default: return "\(minutes) 分钟"
        }
    }

    /// 快捷面板胶囊上的短标题 —— 一行要并排放下全部档位，写不开完整的"分钟/小时"。
    static func shortTitle(forMinutes minutes: Int) -> String {
        switch minutes {
        case 0: return "持续"
        case let m where m % 60 == 0: return "\(m / 60) 时"
        default: return "\(minutes) 分"
        }
    }

    /// 剩余时间读数。超过一小时带上小时位，否则只给 `分:秒`。
    static func readableRemaining(_ seconds: TimeInterval) -> String {
        let total = max(Int(seconds.rounded(.up)), 0)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    /// 把配置里读出来的值收敛到合法档位，对不上的一律当成"不自动关闭"。
    static func normalized(_ minutes: Int) -> Int {
        options.contains(minutes) ? minutes : 0
    }
}
