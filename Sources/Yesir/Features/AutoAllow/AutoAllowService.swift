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
    private let scanQueue = DispatchQueue(label: "com.yesir.autoallow.scan", qos: .utility)
    private var scanInFlight = false
    private var ocrInFlight = false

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

    private(set) var isActive = false
    private(set) var totalActions = 0
    private(set) var lastActionDescription: String?
    private(set) var lastSkipDescription: String?

    private init() {}

    // MARK: - 开关

    func setEnabled(_ enabled: Bool) {
        Preferences.shared.autoAllowEnabled = enabled
        if enabled { start() } else { stop() }
    }

    func toggle() {
        setEnabled(!isActive)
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

        isActive = true
        scheduleTimer()

        let scope = Preferences.shared.autoAllowRestrictToWhitelist ? "白名单应用" : "全部应用"
        ActivityLog.shared.log(
            "自动同意 AI 授权已开启（引擎：AX 按钮 + 终端提示 + OCR，范围：\(scope)）",
            level: .action
        )
        notifyStateChange()
    }

    func stop() {
        guard isActive || timer != nil else { return }
        timer?.invalidate()
        timer = nil
        isActive = false
        handledSignatures.removeAll()
        attempts.removeAll()
        stability.reset()
        ActivityLog.shared.log("自动同意 AI 授权已关闭", level: .info)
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

        // 清洁模式期间不动作：用户正在擦键盘，屏幕上的一切都不该被点
        guard !KeyboardCleaningService.shared.isActive,
              !KeyboardCleaningService.shared.isCountingDown else { return }

        let rules = RuleSet.current()
        let apps = targetApplications(rules: rules)
        guard !apps.isEmpty else { return }

        // AX + 终端引擎：同步，放后台队列
        if !scanInFlight {
            scanInFlight = true
            scanQueue.async { [weak self] in
                guard let self else { return }
                var candidates: [AllowCandidate] = []
                for app in apps {
                    candidates.append(contentsOf: AXButtonEngine.scan(app: app, rules: rules))
                    if Self.isTerminal(app) {
                        candidates.append(contentsOf: TerminalPromptEngine.scan(app: app, rules: rules))
                    }
                }
                DispatchQueue.main.async {
                    self.scanInFlight = false
                    self.process(candidates, rules: rules)
                }
            }
        }

        // OCR 引擎：异步且慢，单独 in-flight 控制
        if !ocrInFlight, PermissionManager.hasScreenRecording {
            ocrInFlight = true
            Task { [weak self] in
                guard let self else { return }
                let found = await ScreenOCREngine.scan(apps: apps, rules: rules)
                await MainActor.run {
                    self.ocrInFlight = false
                    self.process(found, rules: rules)
                }
            }
        }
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

    // MARK: - 状态描述

    var statusDescription: String {
        if !isActive { return "已关闭" }
        if totalActions == 0 { return "监听中" }
        return "监听中 · 已确认 \(totalActions) 次"
    }
}
