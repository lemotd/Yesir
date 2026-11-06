import AppKit
import Combine
import ServiceManagement

/// 两条倒计时条的展开比例（0…1）。
///
/// 由 StatusBarController 跟着屏幕刷新逐帧写入，SwiftUI 这边不做动画：popover 的
/// 窗口高度只能由 AppKit 动画，两边各跑一段动画的话每帧都对不齐，看着就是内容区
/// 在抖。现在内容高度和窗口高度都由这个比例算出来，不可能错位。
///
/// 为什么不并进 QuickPanelModel：这两个值每帧都变，而 model 一变整个面板的 body
/// 都要重算（五个原生开关、一排按钮…），实测每帧同步耗时 14–23ms，帧率被压到
/// 30fps。单独拎出来之后，每帧只有倒计时条这一小块在重算。
final class AutoOffBarState: ObservableObject {
    @Published var autoAllowFraction: CGFloat = 0
    @Published var keepAwakeFraction: CGFloat = 0

    /// 「最近动作」的展开比例，和倒计时条共用同一套逐帧动画。
    @Published var logFraction: CGFloat = 0

    /// 「最近动作」完全展开时占的高度，只在动画期间有值。
    ///
    /// 这一段的高度取决于有多少条记录，不是常数，所以动画开始前由
    /// StatusBarController 量一次、钉住；动画结束后清零，回到按内容自然撑开 ——
    /// 这样展开期间新来的日志照样能把面板顶高。
    @Published var logHeight: CGFloat = 0
}

/// 快捷面板的数据源。
///
/// 状态不做副本，全部实时从各服务读取，只负责在下面两种时机触发重绘：
/// - 服务/配置发出变更通知；
/// - 面板可见期间的 1 秒心跳（最近动作这类文案会自己走）。
final class QuickPanelModel: ObservableObject {

    /// 需要关掉面板再做的事情由外部注入（面板本身不知道 popover 的存在）。
    var onOpenSettings: (() -> Void)?
    var onQuit: (() -> Void)?
    var onRequestClose: (() -> Void)?



    /// 底部"最近动作"是否展开。
    @Published var showsLog = false

    /// 两条倒计时条的展开比例，单独一个对象装着（原因见 `AutoOffBarState`）。
    let bars = AutoOffBarState()

    private let autoAllow = AutoAllowService.shared
    private let keepAwake = KeepAwakeService.shared
    private let cleaning = KeyboardCleaningService.shared

    private var observers: [NSObjectProtocol] = []
    private var heartbeat: Timer?

    init() {
        for name in [AutoAllowService.didChangeState,
                     KeepAwakeService.didChangeState,
                     KeyboardCleaningService.didChangeState,
                     Preferences.didChange,
                     ActivityLog.didAppend,
                     UpdateService.didChangeState] {
            let token = NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                self?.objectWillChange.send()
            }
            observers.append(token)
        }
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        heartbeat?.invalidate()
    }

    // MARK: - 生命周期

    func panelDidOpen() {
        showsLog = false
        heartbeat?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            self?.objectWillChange.send()
        }
        timer.tolerance = 0.3
        RunLoop.main.add(timer, forMode: .common)
        heartbeat = timer
    }

    func panelDidClose() {
        heartbeat?.invalidate()
        heartbeat = nil
    }

    // MARK: - 权限提醒

    var needsAccessibility: Bool { !PermissionManager.hasAccessibility }

    /// OCR 是恒开的兜底引擎，缺权限就等于少一层覆盖，值得提醒。
    var needsScreenRecording: Bool {
        !PermissionManager.hasScreenRecording
    }

    // MARK: - 自动同意 AI 授权

    var autoAllowOn: Bool { autoAllow.isActive }

    /// 副标题只讲"这个开关是干什么的"，开没开由右侧开关和图标表达，不随状态改写。
    /// 唯一的例外是倒计时：那是个会自己走到头的状态，必须让用户看见还剩多久。
    var autoAllowSubtitle: String {
        countdownText(autoAllow.autoOffRemaining) ?? "自动点击 allow 按钮"
    }

    func toggleAutoAllow() { autoAllow.toggle() }

    var autoAllowAutoOffMinutes: Int { Preferences.shared.autoAllowAutoOffMinutes }

    func setAutoAllowAutoOff(_ minutes: Int) {
        autoAllow.setAutoOffMinutes(minutes)
        objectWillChange.send()
    }

    // MARK: - 保持亮屏

    var keepAwakeOn: Bool { keepAwake.isActive }

    var keepAwakeSubtitle: String {
        countdownText(keepAwake.autoOffRemaining) ?? "不息屏、不待机、不进屏保"
    }

    func toggleKeepAwake() { keepAwake.toggle() }

    var keepAwakeAutoOffMinutes: Int { Preferences.shared.keepAwakeAutoOffMinutes }

    func setKeepAwakeAutoOff(_ minutes: Int) {
        keepAwake.setAutoOffMinutes(minutes)
        objectWillChange.send()
    }

    // MARK: - 倒计时

    /// 倒计时读数。没在计时就返回 nil，由各功能用自己的常规副标题兜底。
    /// 读数靠面板打开期间的 1 秒心跳走字，服务层不必为了显示每秒唤醒一次。
    private func countdownText(_ remaining: TimeInterval?) -> String? {
        guard let remaining else { return nil }
        return "\(AutoOffTimer.readableRemaining(remaining)) 后自动关闭"
    }

    // MARK: - 清洁键盘

    var cleaningOn: Bool { cleaning.isActive || cleaning.isCountingDown }

    let cleaningSubtitle = "屏蔽键盘按键"

    func toggleCleaning() {
        let starting = !cleaningOn
        cleaning.toggle()
        // 开启后全屏遮罩才是主角，面板该让位
        if starting, cleaningOn { onRequestClose?() }
    }

    // MARK: - 开机启动

    var launchAtLoginOn: Bool { LoginItem.isEnabled }

    /// 正常的开/关状态右边的开关已经说清楚了，只有需要用户额外处理的状态才写出来。
    var launchAtLoginSubtitle: String {
        switch LoginItem.status {
        case .enabled, .notRegistered: return "登录后自动运行"
        default: return LoginItem.statusDescription
        }
    }

    func toggleLaunchAtLogin() {
        let target = !LoginItem.isEnabled
        guard case .failure(let error) = LoginItem.setEnabled(target) else {
            objectWillChange.send()
            return
        }
        onRequestClose?()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "设置开机启动失败"
        alert.informativeText = """
        \(error.localizedDescription)

        未签名或 ad-hoc 签名的应用注册登录项时系统可能拒绝。可以改用「系统设置 → 通用 → 登录项」手动添加 Yesir.app。
        """
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
        objectWillChange.send()
    }

    // MARK: - 日志与权限

    /// 面板只做"瞄一眼"，多了会把面板撑得很长，完整历史看 Console。
    var logEntries: [ActivityLog.Entry] { ActivityLog.shared.recent(8) }

    func clearLog() {
        ActivityLog.shared.clear()
        objectWillChange.send()
    }

    func openAccessibilitySettings() {
        onRequestClose?()
        PermissionManager.openAccessibilitySettings()
    }

    func openScreenRecordingSettings() {
        onRequestClose?()
        // 必须先发一次系统请求：从没请求过屏幕捕获的应用不会出现在
        // 「隐私与安全性 → 录屏与系统录音」列表里，用户点开设置也找不到 Yesir。
        PermissionManager.requestScreenRecording()
        PermissionManager.openScreenRecordingSettings()
    }

    // MARK: - 软件更新

    /// 有新版本且用户还没进「关于」页看过，就在「设置…」上点个红点。
    /// 面板里不摆更新行：更新不是功能开关，和上面三行不是一类东西。
    var hasUpdateBadge: Bool { UpdateService.shared.hasUnseenUpdate }

    func openSettings() { onOpenSettings?() }
    func quit() { onQuit?() }
}
