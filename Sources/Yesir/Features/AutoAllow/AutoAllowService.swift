import AppKit
import ApplicationServices

/// 自动同意 AI 授权的编排层。
///
/// 三个引擎恒定全开，不做成开关：单独关掉任何一个只会留下识别盲区，
/// 而真正决定安不安全的是后面的闸门，不是少跑一个引擎。
/// OCR 依赖屏幕录制权限，没授权就自动跳过，不影响另外两个。
///
/// 每个 tick 依次跑三个引擎，把候选汇总后过一遍安全闸门，通过的才执行：
/// - 硬黑名单（系统安全窗口）
/// - 危险词（按钮文案 + 弹窗上下文）
/// - 冷却（同一个按钮短时间内不重复处理）
/// - 限流（每分钟上限，防止逻辑失控时疯狂点击）
final class AutoAllowService {

    static let shared = AutoAllowService()

    static let didChangeState = Notification.Name("YesirAutoAllowDidChangeState")

    /// 已知终端应用，终端引擎只对这些进程生效。
    private static let terminalBundlePrefixes = [
        "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.",
        "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "co.zeit.hyper",
        "org.alacritty", "com.raphaelamorim.rio", "com.tabby", "io.alacritty",
        "com.github.wez.wezterm", "org.tabby"
    ]

    private var timer: Timer?
    private var scanQueue = DispatchQueue(label: "com.yesir.autoallow.scan", qos: .utility)
    private var scanInFlight = false
    private var ocrInFlight = false

    /// 扫描轮次号。看门狗作废一轮卡死的扫描时 +1，迟到的结果靠它被丢掉，
    /// 不会回头把已经复位的 in-flight 标志又改回去、也不会拿旧界面做判断。
    private var scanEpoch = 0
    private var ocrEpoch = 0
    private var scanStartedAt: CFAbsoluteTime?
    private var ocrStartedAt: CFAbsoluteTime?
    private var ocrTask: Task<Void, Never>?

    /// 上一次 tick 的时刻，看门狗用它判断扫描循环是不是已经不走了。
    private var lastTickAt: CFAbsoluteTime = 0
    /// 全局模式下轮换起点，避免时间闸总是掐在同一批应用上，后面的永远轮不到。
    private var scanCursor = 0

    private var watchdog: DispatchSourceTimer?
    private let watchdogQueue = DispatchQueue(label: "com.yesir.autoallow.watchdog", qos: .utility)
    private var activityToken: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?

    /// 一轮扫描（所有目标应用加在一起）的墙钟上限。
    private let roundTimeLimit: CFAbsoluteTime = 6
    /// 超过这个时长还没回来，就判定这一轮卡死了。
    ///
    /// 正常一轮受 `roundTimeLimit` 约束，到不了这里；留出三倍余量是为了
    /// 不把"慢"误判成"死"——误判的代价是白换一次队列。
    private let scanStuckTimeout: CFAbsoluteTime = 20
    /// OCR 一轮要截图 + Vision 识别最多 3 个窗口，正常几秒；
    /// ScreenCaptureKit 偶发不回话（replayd 卡住）就靠这个超时解开。
    private let ocrStuckTimeout: CFAbsoluteTime = 30
    /// 看门狗自检间隔。
    private let watchdogInterval: CFAbsoluteTime = 5

    /// 签名 → 上次处理时间，用于冷却。
    private var handledSignatures: [String: CFAbsoluteTime] = [:]
    private let cooldown: CFAbsoluteTime = 2.5

    /// 同一个按钮被反复确认的记录，用于指数退避。
    ///
    /// 点下去了、按钮却还在，说明这一下没生效（坐标偏了、点在标签上、窗口不在前台）。
    /// 不退避的话就会每 2.5 秒重来一次，几十秒就把每分钟的动作配额刷满，
    /// 后面真正能点的按钮全被"已达上限"挡在门外——用户看到的就是"它点不到"。
    private struct Attempt {
        var lastAt: CFAbsoluteTime
        var count: Int
    }
    private var attempts: [String: Attempt] = [:]
    /// 超过这个间隔再见到同一个签名，视为新弹窗，重新计数。
    private let attemptResetInterval: CFAbsoluteTime = 20
    private let maxCooldown: CFAbsoluteTime = 60

    private let stability = StabilityTracker()

    /// 近期动作时间戳，用于每分钟限流。
    private var actionTimestamps: [CFAbsoluteTime] = []

    /// 屏幕录制的引导每个进程只弹一次，用户拒绝了就别再拦他。
    private var didPromptScreenRecording = false

    /// 倒计时自动关闭，跟着 `start` / `stop` 起停。
    private lazy var autoOff = AutoOffTimer { [weak self] in
        self?.autoOffDidExpire()
    }

    private(set) var isActive = false
    private(set) var totalActions = 0
    private(set) var lastActionDescription: String?
    private(set) var lastSkipDescription: String?
    /// 看门狗出手的次数。开关是开的、却一次都没动过，看这个数能分清
    /// 是"没遇到弹窗"还是"循环一直在卡住重启"。
    private(set) var selfHealCount = 0

    private init() {
        // 睡眠期间定时器不走，醒来时 in-flight 标志可能还停在睡前那一轮上；
        // 定时器本身也可能已经不再触发。醒来统一重建一次，别等看门狗。
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isActive else { return }
            self.invalidateScan()
            self.invalidateOCR()
            self.stability.reset()
            // 睡眠期间没有任何 AX 活动，Chromium 会把完整树收回去
            AXButtonEngine.invalidateTreeState()
            self.lastTickAt = CFAbsoluteTimeGetCurrent()
            self.scheduleTimer()
            self.startWatchdog()
            ActivityLog.shared.log("系统唤醒，自动同意的扫描循环已重建", level: .info)
        }
    }

    // MARK: - 开关

    func setEnabled(_ enabled: Bool) {
        Preferences.shared.autoAllowEnabled = enabled
        if enabled { start() } else { stop() }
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
        guard target != Preferences.shared.autoAllowAutoOffMinutes else { return }
        Preferences.shared.autoAllowAutoOffMinutes = target
        guard isActive else { return }
        autoOff.start(minutes: target)
        if target > 0 {
            ActivityLog.shared.log(
                "自动同意 AI 授权将在 \(AutoOffTimer.title(forMinutes: target))后自动关闭", level: .info
            )
        } else {
            ActivityLog.shared.log("自动同意 AI 授权已取消倒计时", level: .info)
        }
    }

    /// 按当前配置（重新）开始计时。
    private func beginAutoOff(announce: Bool) {
        let minutes = Preferences.shared.autoAllowAutoOffMinutes
        autoOff.start(minutes: minutes)
        guard announce, minutes > 0 else { return }
        ActivityLog.shared.log(
            "自动同意 AI 授权将在 \(AutoOffTimer.title(forMinutes: minutes))后自动关闭", level: .info
        )
    }

    /// 倒计时到点 = 用户自己把开关关掉，配置也跟着写回 false，下次启动不会又开起来。
    private func autoOffDidExpire() {
        guard isActive else { return }
        Preferences.shared.autoAllowEnabled = false
        stop(silent: true)
        ActivityLog.shared.log("自动同意 AI 授权倒计时结束，已自动关闭", level: .action)
    }

    /// 启动时恢复上次状态。这里用静默模式：开机自启的场景下弹一个模态框
    /// 拦在用户面前很讨嫌，缺权限就安静地降级，等用户自己点开关时再引导。
    func restoreFromPreferences() {
        if Preferences.shared.autoAllowEnabled {
            start(silent: true)
        }
    }

    func start(silent: Bool = false) {
        guard !isActive else { return }
        guard PermissionManager.hasAccessibility else {
            ActivityLog.shared.log("自动同意 AI 授权需要辅助功能权限，已暂时关闭", level: .warn)
            Preferences.shared.autoAllowEnabled = false
            if !silent {
                PermissionManager.promptForAccessibility(featureName: "自动同意 AI 授权")
            }
            notifyStateChange()
            return
        }

        // OCR 是恒开的兜底引擎，缺权限时只降级，不阻止另外两个引擎工作
        if !PermissionManager.hasScreenRecording {
            ActivityLog.shared.log("OCR 引擎缺少屏幕录制权限，本次将跳过该引擎", level: .warn)
            if !silent, !didPromptScreenRecording {
                didPromptScreenRecording = true
                PermissionManager.promptForScreenRecording()
            }
        }

        // 超时必须设成进程级的，否则只有 app 元素受保护，子元素照样能把扫描卡住
        AX.installGlobalTimeout()
        // 关着的这段时间里 Chromium 多半已经把完整 AX 树收回去了，
        // 重新打开就当没设过，第一轮一律重设一次
        AXButtonEngine.invalidateTreeState()

        isActive = true
        beginActivityAssertion()
        lastTickAt = CFAbsoluteTimeGetCurrent()
        scheduleTimer()
        startWatchdog()

        let scope = Preferences.shared.autoAllowRestrictToWhitelist ? "白名单应用" : "全部应用"
        ActivityLog.shared.log(
            "自动同意 AI 授权已开启（引擎：AX 按钮 + 终端提示 + OCR，范围：\(scope)）",
            level: .action
        )
        // 挂在 start 里而不是 setEnabled 里：上面缺权限的分支会直接退出，
        // 那种情况下功能并没有真的开起来，不该挂倒计时。
        beginAutoOff(announce: !silent)
        notifyStateChange()
    }

    func stop(silent: Bool = false) {
        guard isActive || timer != nil else { return }
        timer?.invalidate()
        timer = nil
        autoOff.cancel()
        stopWatchdog()
        endActivityAssertion()
        invalidateScan()
        invalidateOCR()
        isActive = false
        handledSignatures.removeAll()
        attempts.removeAll()
        stability.reset()
        if !silent {
            ActivityLog.shared.log("自动同意 AI 授权已关闭", level: .info)
        }
        notifyStateChange()
    }

    /// 配置改变后重建定时器（扫描间隔可能变了）。
    func reapplyIfActive() {
        guard isActive else { return }
        scheduleTimer()
    }

    private func scheduleTimer() {
        timer?.invalidate()
        let interval = Preferences.shared.autoAllowScanInterval
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.tick()
        }
        t.tolerance = interval * 0.3
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    // MARK: - 扫描循环

    private func tick() {
        guard isActive else { return }

        // 心跳。放在所有 guard 之前：下面任何一条提前返回都属于"循环还活着"，
        // 不该被看门狗当成静默。
        lastTickAt = CFAbsoluteTimeGetCurrent()

        // 清洁模式期间不动作：用户正在擦键盘，屏幕上的一切都不该被点
        guard !KeyboardCleaningService.shared.isActive,
              !KeyboardCleaningService.shared.isCountingDown else { return }

        let rules = RuleSet.current()
        let apps = orderedForScan(targetApplications(rules: rules))
        guard !apps.isEmpty else { return }

        // AX + 终端引擎：同步，放后台队列
        if !scanInFlight {
            scanInFlight = true
            scanStartedAt = CFAbsoluteTimeGetCurrent()
            let epoch = scanEpoch
            // 队列是 var（看门狗判定卡死后会换掉），这里取本轮用的那一个
            scanQueue.async { [weak self] in
                guard let self else { return }
                // 一轮的总时限。单个应用再给一道更紧的闸，免得第一个慢应用
                // 把整轮吃完，后面的一个都轮不到。
                let roundDeadline = CFAbsoluteTimeGetCurrent() + self.roundTimeLimit
                var candidates: [AllowCandidate] = []
                for app in apps {
                    let now = CFAbsoluteTimeGetCurrent()
                    if now > roundDeadline { break }
                    let deadline = min(now + AXButtonEngine.scanTimeLimit, roundDeadline)
                    candidates.append(contentsOf:
                        AXButtonEngine.scan(app: app, rules: rules, deadline: deadline))
                    if Self.isTerminal(app) {
                        // 终端引擎另给一小段时限：上面那道闸可能已经被用光，
                        // 共用的话终端提示就永远读不到了。
                        let terminalDeadline = min(
                            CFAbsoluteTimeGetCurrent() + TerminalPromptEngine.scanTimeLimit,
                            roundDeadline + TerminalPromptEngine.scanTimeLimit
                        )
                        candidates.append(contentsOf: TerminalPromptEngine.scan(
                            app: app, rules: rules, deadline: terminalDeadline))
                    }
                }
                DispatchQueue.main.async {
                    // 这一轮已被看门狗作废（判定卡死、队列也换了），结果直接丢掉：
                    // 既不能把新一轮的 in-flight 标志复位，也不该拿过期的界面做判断。
                    guard epoch == self.scanEpoch else { return }
                    self.scanInFlight = false
                    self.scanStartedAt = nil
                    self.process(candidates, rules: rules)
                }
            }
        }

        // OCR 引擎：异步且慢，单独 in-flight 控制
        if !ocrInFlight, PermissionManager.hasScreenRecording {
            ocrInFlight = true
            ocrStartedAt = CFAbsoluteTimeGetCurrent()
            let epoch = ocrEpoch
            ocrTask = Task { [weak self] in
                guard let self else { return }
                let found = await ScreenOCREngine.scan(apps: apps, rules: rules)
                await MainActor.run {
                    guard epoch == self.ocrEpoch else { return }
                    self.ocrInFlight = false
                    self.ocrStartedAt = nil
                    self.ocrTask = nil
                    self.process(found, rules: rules)
                }
            }
        }
    }

    /// 本轮的扫描顺序：前台应用排第一，其余轮换起点。
    ///
    /// 一轮有总时限，排在后面的应用可能被掐掉。固定顺序的话，被掐掉的永远是
    /// 同一批；轮换一下至少保证每个应用都轮得到。前台应用插在最前面是因为
    /// 用户在等的那个弹窗，十次有九次就在他正看着的应用里。
    private func orderedForScan(_ apps: [NSRunningApplication]) -> [NSRunningApplication] {
        guard apps.count > 1 else { return apps }
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var rest = apps.filter { $0.processIdentifier != frontPID }
        if rest.count > 1 {
            scanCursor = (scanCursor + 1) % rest.count
            rest = Array(rest[scanCursor...] + rest[..<scanCursor])
        }
        if let frontPID, let front = apps.first(where: { $0.processIdentifier == frontPID }) {
            return [front] + rest
        }
        return rest
    }

    private func targetApplications(rules: RuleSet) -> [NSRunningApplication] {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let workspace = NSWorkspace.shared

        var apps: [NSRunningApplication]
        if rules.requireFrontmost {
            apps = workspace.frontmostApplication.map { [$0] } ?? []
        } else {
            apps = workspace.runningApplications
        }

        return apps.filter { app in
            guard app.processIdentifier != selfPID else { return false }
            guard !app.isTerminated else { return false }
            guard !MatchRules.isHardBlocked(bundleID: app.bundleIdentifier,
                                            processName: app.localizedName) else { return false }
            if rules.restrictToWhitelist {
                return MatchRules.isWhitelisted(bundleID: app.bundleIdentifier, whitelist: rules.whitelist)
            }
            // 全局模式下只看有正常界面的应用，避免遍历大量后台 agent
            return app.activationPolicy == .regular
        }
    }

    private static func isTerminal(_ app: NSRunningApplication) -> Bool {
        guard let id = app.bundleIdentifier?.lowercased() else { return false }
        return terminalBundlePrefixes.contains { id.hasPrefix($0) }
    }

    // MARK: - 执行

    private func process(_ candidates: [AllowCandidate], rules: RuleSet) {
        guard isActive, !candidates.isEmpty else { return }
        pruneExpired()

        // 一轮只动一个按钮，所以顺序就是取舍：先 AX 后 OCR，先"只授权一次"后"永久授权"。
        // 同一档里取位置最靠下的——聊天式界面里新卡片总在底部，上面那些是已经处理完的历史。
        let ordered = candidates.sorted { a, b in
            if a.priority != b.priority { return a.priority < b.priority }
            return a.frame.origin.y > b.frame.origin.y
        }

        for candidate in ordered {
            // 稳定性确认必须排在安全闸门之前：闸门只应该基于完整的界面文本做判断
            guard stability.isStable(candidate) else { continue }

            // 安全闸门
            if let reason = rules.rejectionReason(for: candidate) {
                let key = candidate.signature
                if handledSignatures[key] == nil {
                    handledSignatures[key] = CFAbsoluteTimeGetCurrent()
                    lastSkipDescription = "\(candidate.displayTarget)：\(reason)"
                    ActivityLog.shared.log("跳过 \(candidate.displayTarget) — \(reason)", level: .warn)
                    notifyStateChange()
                }
                continue
            }

            // 冷却。点过还在的按钮冷却时间逐次翻倍，别把配额耗在点不动的东西上。
            if let last = handledSignatures[candidate.signature],
               CFAbsoluteTimeGetCurrent() - last < cooldown(for: candidate.signature) {
                continue
            }

            // 限流
            guard withinRateLimit() else {
                ActivityLog.shared.log(
                    "已达每分钟上限（\(Preferences.shared.autoAllowMaxClicksPerMinute) 次），本轮跳过",
                    level: .warn
                )
                return
            }

            handledSignatures[candidate.signature] = CFAbsoluteTimeGetCurrent()
            if execute(candidate) {
                let retries = recordAttempt(candidate.signature)
                actionTimestamps.append(CFAbsoluteTimeGetCurrent())
                totalActions += 1
                lastActionDescription = candidate.displayTarget
                if retries > 1 {
                    // 同一个按钮又点了一次，说明上一下没生效。说出来，
                    // 否则日志里只会看到一串"自动确认"，看着像成功了 N 次。
                    ActivityLog.shared.log(
                        "再次确认 \(candidate.displayTarget)  [\(candidate.source.rawValue)]"
                        + " — 第 \(retries) 次，上次似乎没生效，\(Int(cooldown(for: candidate.signature))) 秒内不再重试",
                        level: .warn
                    )
                } else {
                    ActivityLog.shared.log(
                        "自动确认 \(candidate.displayTarget)  [\(candidate.source.rawValue)]",
                        level: .action
                    )
                }
                if Preferences.shared.autoAllowPlaySound {
                    NSSound(named: "Tink")?.play()
                }
                notifyStateChange()
                // 一轮只处理一个，避免连点造成不可控的连锁确认
                return
            }
        }
    }

    /// 记录一次动作，返回这个按钮连续被点的次数。
    private func recordAttempt(_ signature: String) -> Int {
        let now = CFAbsoluteTimeGetCurrent()
        if let existing = attempts[signature], now - existing.lastAt < attemptResetInterval {
            attempts[signature] = Attempt(lastAt: now, count: existing.count + 1)
            return existing.count + 1
        }
        // 隔得够久说明是新弹窗恰好复用了同一个位置和文案，重新算
        attempts[signature] = Attempt(lastAt: now, count: 1)
        return 1
    }

    /// 这个按钮当前的冷却时长。每多点一次翻一倍，封顶 60 秒。
    private func cooldown(for signature: String) -> CFAbsoluteTime {
        guard let attempt = attempts[signature], attempt.count > 1 else { return cooldown }
        let factor = pow(2.0, Double(attempt.count - 1))
        return min(cooldown * factor, maxCooldown)
    }

    private func execute(_ candidate: AllowCandidate) -> Bool {
        switch candidate.source {
        case .accessibility:
            guard let element = candidate.element else { return false }
            return AX.press(element)
        case .terminal:
            guard let keystroke = candidate.keystroke else { return false }
            return TerminalPromptEngine.send(keystroke, to: candidate.pid)
        case .ocr:
            return ScreenOCREngine.click(
                at: CGPoint(x: candidate.frame.midX, y: candidate.frame.midY),
                pid: candidate.pid
            )
        }
    }

    private func withinRateLimit() -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        actionTimestamps = actionTimestamps.filter { now - $0 < 60 }
        return actionTimestamps.count < Preferences.shared.autoAllowMaxClicksPerMinute
    }

    private func pruneExpired() {
        let now = CFAbsoluteTimeGetCurrent()
        // 保留时间要盖住最长的冷却，否则记录先过期、冷却就形同虚设
        handledSignatures = handledSignatures.filter { now - $0.value < maxCooldown * 2 }
        attempts = attempts.filter { now - $0.value.lastAt < maxCooldown * 2 }
        stability.prune()
    }

    private func notifyStateChange() {
        NotificationCenter.default.post(name: AutoAllowService.didChangeState, object: nil)
    }

    // MARK: - 自愈

    /// 看门狗。
    ///
    /// 它存在的原因是"开关还开着、但已经不干活了"这一类故障：扫描循环靠
    /// in-flight 标志防重入，只要有一轮没能回来复位，后面每一轮都会被跳过，
    /// 而界面上一切正常——用户只能重启应用。已知能把一轮拖住不返回的有两处：
    /// 目标进程的 AX 服务不回话，以及 ScreenCaptureKit 偶发卡死。
    /// 两者都在进程外，修不掉，所以这里只做一件事：定期检查，卡住就解开。
    ///
    /// 用 dispatch timer 而不是 Timer：它不挂在主线程的 run loop 上，
    /// 主 run loop 自己被节流或拖慢时，这一路还走得动。
    private func startWatchdog() {
        stopWatchdog()
        let t = DispatchSource.makeTimerSource(queue: watchdogQueue)
        t.schedule(deadline: .now() + watchdogInterval,
                   repeating: watchdogInterval,
                   leeway: .seconds(1))
        t.setEventHandler { [weak self] in
            DispatchQueue.main.async { self?.checkHealth() }
        }
        t.resume()
        watchdog = t
    }

    private func stopWatchdog() {
        watchdog?.cancel()
        watchdog = nil
    }

    private func checkHealth() {
        guard isActive else { return }
        let now = CFAbsoluteTimeGetCurrent()

        if scanInFlight, let started = scanStartedAt, now - started > scanStuckTimeout {
            invalidateScan(reason: "AX 扫描卡住 \(Int(now - started)) 秒")
            // 光复位标志不够：卡住的那一轮还占着串行队列，下一轮会排在它后面，
            // 一样跑不起来。所以连队列一起换掉，旧队列连同它卡着的线程交给系统，
            // 迟到的结果靠轮次号作废。
            scanQueue = DispatchQueue(label: "com.yesir.autoallow.scan.\(scanEpoch)", qos: .utility)
        }

        if ocrInFlight, let started = ocrStartedAt, now - started > ocrStuckTimeout {
            invalidateOCR(reason: "OCR 扫描卡住 \(Int(now - started)) 秒")
        }

        // 定时器自己不走了（被系统节流、或 run loop 上的 timer 丢了）就重建。
        let interval = Preferences.shared.autoAllowScanInterval
        let silence = now - lastTickAt
        if silence > max(interval * 8, 15) {
            selfHealCount += 1
            lastTickAt = now
            scheduleTimer()
            ActivityLog.shared.log(
                "扫描循环已静默 \(Int(silence)) 秒，已重建定时器", level: .warn
            )
            notifyStateChange()
        }
    }

    /// 作废当前这一轮 AX / 终端扫描。带 reason 表示是看门狗出手，要记一笔。
    private func invalidateScan(reason: String? = nil) {
        scanEpoch &+= 1
        scanInFlight = false
        scanStartedAt = nil
        guard let reason else { return }
        selfHealCount += 1
        ActivityLog.shared.log("\(reason)，已放弃该轮并恢复扫描", level: .warn)
        notifyStateChange()
    }

    private func invalidateOCR(reason: String? = nil) {
        ocrEpoch &+= 1
        ocrInFlight = false
        ocrStartedAt = nil
        ocrTask?.cancel()
        ocrTask = nil
        guard let reason else { return }
        selfHealCount += 1
        ActivityLog.shared.log("\(reason)，已放弃该轮并恢复扫描", level: .warn)
        notifyStateChange()
    }

    /// 压制 App Nap。
    ///
    /// Yesir 是 LSUIElement 应用，常态下没有可见窗口、也不出声——正好是 App Nap
    /// 的目标。被 nap 之后系统会把定时器大幅合并延后，0.8 秒的扫描间隔可以被
    /// 拉到分钟级，表现就是"开着但半天不响应一次"。功能开着期间登记一个
    /// user-initiated 活动即可豁免，关掉就撤销，不白占资源。
    ///
    /// 用 AllowingIdleSystemSleep：阻止待机是「保持亮屏」的职责，这里不越界。
    private func beginActivityAssertion() {
        guard activityToken == nil else { return }
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Yesir auto-allow scanning"
        )
    }

    private func endActivityAssertion() {
        guard let activityToken else { return }
        ProcessInfo.processInfo.endActivity(activityToken)
        self.activityToken = nil
    }

    // MARK: - 状态描述

    var statusDescription: String {
        if !isActive { return "已关闭" }
        if totalActions == 0 { return "监听中" }
        return "监听中 · 已确认 \(totalActions) 次"
    }
}
