import AppKit
import Combine
import ServiceManagement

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
                     ActivityLog.didAppend] {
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
    let autoAllowSubtitle = "自动点击 allow 按钮"

    func toggleAutoAllow() { autoAllow.toggle() }

    // MARK: - 保持亮屏

    var keepAwakeOn: Bool { keepAwake.isActive }

    let keepAwakeSubtitle = "不息屏、不待机、不进屏保"

    func toggleKeepAwake() { keepAwake.toggle() }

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

    func openSettings() { onOpenSettings?() }
    func quit() { onQuit?() }
}
