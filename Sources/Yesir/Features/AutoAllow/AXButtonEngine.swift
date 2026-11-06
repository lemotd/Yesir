import AppKit
import ApplicationServices

/// 引擎一：通过 Accessibility 树查找确认按钮。
///
/// 覆盖绝大多数 GUI 场景（原生 sheet、Electron 里带 role=button 的自绘按钮）。
/// 命中后用 AXPress 触发，不移动鼠标、不抢焦点，对用户当前操作零干扰。
enum AXButtonEngine {

    /// 单次扫描的节点预算，防止在 IDE 这类超大 AX 树上耗尽时间。
    ///
    /// 取值依据实测：Kiro（Electron）打开完整 AX 树后整棵树 5400~6400 个节点，
    /// 走完一遍约 250ms。旧值 3500 连一棵树都装不下，扫到一半预算就归零，
    /// 而聊天面板恰好排在树的后半段——审批按钮从来没被看见过。
    /// 留到 60000 是给多窗口、多 IDE 同时开着的情况留余量。
    private static let nodeBudget = 60_000

    /// 遍历深度上限。实测 Kiro 的审批按钮在深度 20，嵌套 webview 里的按钮到 28，
    /// 整棵树最深 37。旧值 22 会把嵌套 webview 整块切掉。
    private static let maxDepth = 45

    /// 单次扫描的墙钟上限（秒）。
    ///
    /// 节点预算只挡得住"树太大"，挡不住"树不回话"：目标进程忙的时候每个 AX 调用
    /// 都要耗到超时才返回，几百个节点就足够把一轮扫描拖到分钟级。而编排层靠
    /// in-flight 标志防重入，一轮不回来，后面每一轮都被跳过——用户看到的就是
    /// 功能悄悄失效、只能重启。所以除了节点预算，必须再有一道时间闸。
    static let scanTimeLimit: CFAbsoluteTime = 2.0

    /// 按钮的合理尺寸范围，过滤掉隐藏元素和整块面板。
    private static let minButtonSize = CGSize(width: 24, height: 12)
    private static let maxButtonSize = CGSize(width: 420, height: 140)

    /// 静态状态的锁。
    ///
    /// 正常情况下扫描只在 AutoAllowService 的串行队列上跑，用不着锁；但看门狗
    /// 判定某一轮卡死后会换掉队列，被遗弃的那一轮仍在原线程里跑着，于是会和
    /// 新队列并发访问下面两个变量。Swift 的 Set / struct 并发改写是会崩的，
    /// 所以这里不能省这把锁。
    private static let stateLock = NSLock()

    /// 每个目标进程的完整 AX 树状态。
    private struct TreeState {
        var lastEnabledAt: CFAbsoluteTime = 0
        /// 这个应用是否真的接受过 `AXManualAccessibility`（即它是 Chromium 系）。
        var everEnabled = false
        var maxNodes = 0
        var lastCollapseLogAt: CFAbsoluteTime = 0
    }
    private static var _treeStates: [pid_t: TreeState] = [:]

    /// 多久给同一个进程重设一次 `AXManualAccessibility`。
    ///
    /// 这个属性不能只设一次。Chromium 在检测不到辅助技术活动时会把完整 AX 树
    /// 收回去，而"检测不到"包括任何我们自己停止读取的时间段：功能被关掉、
    /// 倒计时自动关闭、系统睡眠。
    ///
    /// 实测过的一次：Yesir 设好完整树后能正常用 AX 点按钮，用户把功能关掉六分钟
    /// 再打开，这期间整棵树从 2300+ 节点 / 312 个按钮掉回 22 节点 / 6 个按钮，
    /// 只剩原生窗口外壳。而旧实现按 pid 记一笔、永不重设，重新打开后 AX 引擎
    /// 一个候选都出不来，只剩 OCR 兜底去撞坐标——日志里那一串"上次似乎没生效"
    /// 就是这么来的。整个退化没有任何报错，用户能做的只有重启 Yesir
    /// （重启会清空这份记录，于是"重启就好了"）。
    ///
    /// 重设就是一个跨进程写操作，10 秒一次的代价可以忽略。
    private static let fullTreeRefreshInterval: CFAbsoluteTime = 10

    /// 从没接受过这个属性的应用（原生 AppKit 应用）重试得稀疏一些。
    /// 设置失败没有副作用，但也没必要每 10 秒白试一次。
    private static let fullTreeRetryInterval: CFAbsoluteTime = 60

    /// 判定"树被收回去了"的最低规模。低于这个数的应用本来就没什么可收的。
    private static let collapseFloor = 200

    /// 上一次扫描的规模。"识别不到按钮" 有两种完全不同的原因——树里真没有，
    /// 或者根本没扫到那儿——光看结果分不出来，留个计数便于排查。
    struct ScanStats {
        var windows = 0
        var nodes = 0
        var buttons = 0
        var matched = 0
        var budgetExhausted = false
        /// 这一轮是被时间闸掐断的（目标进程响应慢），不是树太大。
        var timedOut = false
    }
    private static var _lastScanStats = ScanStats()

    static var lastScanStats: ScanStats {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastScanStats
    }

    private static func updateStats(_ mutate: (inout ScanStats) -> Void) {
        stateLock.lock()
        mutate(&_lastScanStats)
        stateLock.unlock()
    }

    /// 这一轮是否该给这个 pid（重新）打开完整 AX 树。
    ///
    /// 返回 `shouldSet` = 是否执行设置，`isFirstTime` = 是不是第一次（只有第一次写日志，
    /// 否则每 10 秒一条，200 条的活动日志几分钟就被刷空）。
    private static func fullTreeDecision(pid: pid_t) -> (shouldSet: Bool, isFirstTime: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }

        // 字典只增不减会随应用反复启停慢慢变大，攒多了整体清掉重来，
        // 代价只是多设一次属性。
        if _treeStates.count > 64, _treeStates[pid] == nil {
            _treeStates.removeAll()
        }

        guard var state = _treeStates[pid] else {
            _treeStates[pid] = TreeState(lastEnabledAt: CFAbsoluteTimeGetCurrent())
            return (true, true)
        }
        let interval = state.everEnabled ? fullTreeRefreshInterval : fullTreeRetryInterval
        guard CFAbsoluteTimeGetCurrent() - state.lastEnabledAt >= interval else {
            return (false, false)
        }
        state.lastEnabledAt = CFAbsoluteTimeGetCurrent()
        _treeStates[pid] = state
        return (true, false)
    }

    private static func recordFullTreeResult(pid: pid_t, succeeded: Bool) {
        guard succeeded else { return }
        stateLock.lock()
        _treeStates[pid]?.everEnabled = true
        stateLock.unlock()
    }

    /// 丢掉所有进程的完整 AX 树记录，下一轮一律重设一次。
    ///
    /// 功能每次开启时调用：停止读取期间 Chromium 很可能已经把树收回去了，
    /// 这样"关掉再打开"就等效于重启 Yesir——而重启正是用户现在的唯一办法。
    static func invalidateTreeState() {
        stateLock.lock()
        _treeStates.removeAll()
        stateLock.unlock()
    }

    /// 记录这一轮的树规模，返回是否判定为"树被收回去了"。
    ///
    /// 退化本身没有任何报错，不主动比一下就只能靠用户感觉"它好像不工作了"。
    /// 判据要同时满足两条：相对自己的历史峰值掉到四分之一以下，而且绝对值已经
    /// 低到只可能是原生外壳（实测塌掉之后是 22 节点 6 按钮）。只看相对值的话，
    /// 用户关掉一个大窗口也会被当成退化；只看绝对值的话，不同应用的树差几个
    /// 数量级，没有一个能通用的阈值。
    private static func noteTreeSize(pid: pid_t, nodes: Int) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard var state = _treeStates[pid] else { return false }

        if nodes > state.maxNodes {
            state.maxNodes = nodes
            _treeStates[pid] = state
            return false
        }
        guard state.maxNodes >= collapseFloor,
              nodes < collapseFloor,
              nodes * 4 < state.maxNodes else { return false }

        // 判定成立：下一轮立刻重设，不等刷新间隔
        state.lastEnabledAt = 0
        let now = CFAbsoluteTimeGetCurrent()
        let shouldLog = now - state.lastCollapseLogAt > 60
        if shouldLog { state.lastCollapseLogAt = now }
        _treeStates[pid] = state
        return shouldLog
    }

    /// - Parameter deadline: 这一轮必须返回的时刻。传 nil 用 `scanTimeLimit` 现算一个。
    static func scan(
        app: NSRunningApplication,
        rules: RuleSet,
        deadline: CFAbsoluteTime? = nil
    ) -> [AllowCandidate] {
        let pid = app.processIdentifier
        guard pid > 0 else { return [] }
        let deadline = deadline ?? (CFAbsoluteTimeGetCurrent() + scanTimeLimit)

        let appElement = AX.application(pid: pid)

        // Electron / Chromium 应用要先要求完整 AX 树，否则只能读到原生外壳，
        // 网页里的按钮一个都看不见。设置后目标进程需要一点时间构建，
        // 本轮可能还是空的，下一轮就有了。
        //
        // 要周期性重设，不能只设一次：Chromium 会把这棵树再收回去，见
        // `fullTreeRefreshInterval` 的说明。
        let decision = fullTreeDecision(pid: pid)
        if decision.shouldSet {
            let ok = AX.enableFullTree(appElement)
            recordFullTreeResult(pid: pid, succeeded: ok)
            if ok, decision.isFirstTime {
                ActivityLog.shared.log(
                    "已为 \(app.localizedName ?? "未知应用") 打开完整辅助功能树（Electron 应用需要）",
                    level: .info
                )
            }
        }

        let windows = AX.windows(appElement).filter { !AX.isMinimized($0) }
        updateStats { $0 = ScanStats(windows: windows.count) }
        guard !windows.isEmpty else { return [] }

        let appName = app.localizedName ?? "未知应用"
        let bundleID = app.bundleIdentifier

        var buttons: [AXUIElement] = []
        var budget = AX.ScanBudget(nodes: nodeBudget, deadline: deadline)

        for window in windows {
            // 有 sheet 时优先只看 sheet，命中率更高也更安全
            let sheets: [AXUIElement] = AX.attribute(window, "AXSheets") ?? []
            let roots = sheets.isEmpty ? [window] : sheets
            for root in roots {
                collectButtons(root, depth: 0, budget: &budget, into: &buttons)
                if budget.exhausted { break }
            }
            if budget.exhausted { break }
        }

        let timedOut = budget.timedOut
        let outOfNodes = budget.nodes <= 0
        let consumedNodes = nodeBudget - budget.nodes
        updateStats {
            $0.nodes = consumedNodes
            $0.buttons = buttons.count
            $0.budgetExhausted = outOfNodes
            $0.timedOut = timedOut
        }

        // 树塌回原生外壳时说出来。这件事没有任何报错，只表现为"从此不出候选"，
        // 不主动报的话用户只能靠重启来试。
        if !timedOut, !outOfNodes, noteTreeSize(pid: pid, nodes: consumedNodes) {
            ActivityLog.shared.log(
                "\(appName) 的辅助功能树被系统收回（本轮仅 \(consumedNodes) 个节点），已重新请求完整树",
                level: .warn
            )
        }

        if outOfNodes {
            // 预算耗尽意味着这棵树没走完，可能漏掉按钮。静默失败会让人以为
            // "识别不到" 是匹配规则的问题，实际是扫描根本没到那儿。
            ActivityLog.shared.log(
                "\(appName) 的界面元素超出单次扫描预算（\(nodeBudget)），本轮可能有遗漏",
                level: .warn
            )
        } else if timedOut {
            // 时间闸掐断：目标进程的 AX 响应慢，不是树大。下一轮还会再试，
            // 这里只记一笔，别让"慢"被误读成"识别不到"。
            ActivityLog.shared.log(
                "\(appName) 的辅助功能响应过慢，本轮扫描在 \(String(format: "%.1f", scanTimeLimit)) 秒处中止",
                level: .warn
            )
        }

        guard !buttons.isEmpty else { return [] }

        var candidates: [AllowCandidate] = []
        for button in buttons {
            // 收按钮没超时也不代表读属性来得及：下面每个按钮还要读标题、
            // 位置和整段上下文，一样是跨进程调用，继续守着同一个截止时间。
            if CFAbsoluteTimeGetCurrent() > deadline { break }
            guard let title = buttonLabel(button),
                  MatchRules.isAllowTitle(title, phrases: rules.allowPhrases) else { continue }
            guard AX.isEnabled(button) else { continue }
            guard let frame = AX.frame(button), isReasonableButton(frame) else { continue }

            let context = dialogContext(for: button, deadline: deadline)
            candidates.append(AllowCandidate(
                source: .accessibility,
                element: button,
                label: title,
                frame: frame,
                contextText: context,
                appName: appName,
                bundleID: bundleID,
                pid: pid,
                keystroke: nil
            ))
        }
        let matched = candidates.count
        updateStats { $0.matched = matched }
        return candidates
    }

    // MARK: - 遍历

    private static func collectButtons(
        _ element: AXUIElement,
        depth: Int,
        budget: inout AX.ScanBudget,
        into result: inout [AXUIElement]
    ) {
        guard depth <= maxDepth, budget.consume() else { return }

        let role = AX.role(element)
        if role == kAXButtonRole as String
            || role == "AXRadioButton"
            || role == kAXMenuItemRole as String {
            result.append(element)
            // 按钮内部不会再嵌套按钮，不必深入
            return
        }

        // 跳过明显不含按钮的重型子树，省下预算
        if let role, skippedRoles.contains(role) { return }

        for child in AX.children(element) {
            collectButtons(child, depth: depth + 1, budget: &budget, into: &result)
            if budget.exhausted { return }
        }
    }

    /// 这些角色是叶子或纯内容节点，子树里不会有确认按钮，跳过以节省预算。
    ///
    /// 注意不能跳过 AXWebArea / AXGroup / AXList：Electron 应用（VS Code、Cursor 等）
    /// 的按钮全都嵌在 AXWebArea 下面。
    private static let skippedRoles: Set<String> = [
        "AXTextArea", "AXTextField", "AXStaticText", "AXImage",
        "AXMenuBar", "AXSlider", "AXProgressIndicator", "AXValueIndicator",
        "AXBusyIndicator", "AXColorWell"
    ]

    private static func buttonLabel(_ element: AXUIElement) -> String? {
        if let t = AX.title(element), !t.trimmingCharacters(in: .whitespaces).isEmpty { return t }
        if let d = AX.descriptionText(element), !d.trimmingCharacters(in: .whitespaces).isEmpty { return d }
        if let v = AX.value(element), !v.trimmingCharacters(in: .whitespaces).isEmpty { return v }
        return nil
    }

    private static func isReasonableButton(_ frame: CGRect) -> Bool {
        guard frame.width >= minButtonSize.width, frame.height >= minButtonSize.height,
              frame.width <= maxButtonSize.width, frame.height <= maxButtonSize.height else {
            return false
        }
        return isOnAnyDisplay(frame)
    }

    /// 元素是否落在某块物理屏幕上，用来滤掉隐藏元素和挪到屏幕外的窗口。
    ///
    /// AX 的 frame 是左上原点的 CG 全局坐标，`CGDisplayBounds` 用的是同一个坐标系，
    /// 直接比较即可；换成 NSScreen 就得做 Y 轴翻转，而"哪块屏是原点屏"在多显示器下
    /// 并不等于 `NSScreen.screens.first`，容易算错。
    private static func isOnAnyDisplay(_ rect: CGRect) -> Bool {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return true }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return true }
        return ids.contains { CGDisplayBounds($0).intersects(rect) }
    }

    // MARK: - 上下文文本

    /// 弹窗正文相对按钮的取值范围（点）。正文在按钮上方，所以上下不对称。
    ///
    /// 光靠 AX 树的层级找不准弹窗边界：Chromium 会把 DOM 里的布局容器压扁，
    /// 从按钮往上第一个能读到尺寸的祖先常常已经是整条侧栏。于是聊天输入框的
    /// 占位文字 "Attach image or document (or hold ⇧ to drag & drop)" 也被当成
    /// 弹窗内容——里面的 "drop" 是危险词，Kiro 的每个审批弹窗都会被它拦掉。
    /// 界面上常驻的东西不该参与这次弹窗的判断，所以再按几何位置筛一遍。
    private static let contextAbove: CGFloat = 420
    private static let contextBelow: CGFloat = 40

    /// 从按钮向上找最近的"对话框级"容器，收集其子树文本用于危险词判定。
    ///
    /// 只取局部容器而不是整个窗口：IDE 窗口里几乎必然出现 delete / remove 之类的词，
    /// 拿整窗文本判定会让功能永远不触发。
    private static func dialogContext(for button: AXUIElement, deadline: CFAbsoluteTime) -> String {
        var scope: AXUIElement = button
        var current: AXUIElement = button
        // AX 读取是跨进程调用，frame 只取一次
        let buttonFrame = AX.frame(button)
        let buttonArea = max((buttonFrame?.width ?? 1) * (buttonFrame?.height ?? 1), 1)
        let screenArea = (NSScreen.main?.frame.width ?? 1920) * (NSScreen.main?.frame.height ?? 1080)

        for _ in 0..<8 {
            guard let parent = AX.attribute(current, kAXParentAttribute as String) as AXUIElement? else { break }
            current = parent
            scope = parent

            let role = AX.role(parent)
            if role == "AXSheet" || AX.subrole(parent) == "AXDialog" { break }
            if role == kAXWindowRole as String { break }

            if let frame = AX.frame(parent) {
                let area = frame.width * frame.height
                // 容器已经足够大（能装下弹窗正文）且没有大到整个窗口，就停在这里
                if area > buttonArea * 6 && area < screenArea * 0.6 { break }
            }
        }

        var texts: [String] = []
        var budget = AX.ScanBudget(nodes: 600, deadline: deadline)
        collectText(scope, depth: 0, budget: &budget, near: buttonFrame, into: &texts)
        return texts.joined(separator: " ")
    }

    private static func collectText(
        _ element: AXUIElement,
        depth: Int,
        budget: inout AX.ScanBudget,
        near buttonFrame: CGRect?,
        into result: inout [String]
    ) {
        guard depth <= 14, budget.consume() else { return }

        let text = AX.allText(element)
        if !text.isEmpty, isNearButton(element, buttonFrame: buttonFrame) {
            result.append(text)
        }

        for child in AX.children(element) {
            collectText(child, depth: depth + 1, budget: &budget, near: buttonFrame, into: &result)
            if budget.exhausted { return }
        }
    }

    /// 这段文字是否属于按钮所在的那个弹窗。
    ///
    /// 容器的 frame 会横跨整个子树，所以只对真正带文字的元素做这个判断，
    /// 不能拿它剪掉子树。读不到位置时一律保留：宁可多算一些内容进危险词检查，
    /// 也不要因为读不到就漏掉本该拦下的弹窗。
    private static func isNearButton(_ element: AXUIElement, buttonFrame: CGRect?) -> Bool {
        guard let buttonFrame, let frame = AX.frame(element) else { return true }
        if frame.maxY < buttonFrame.minY - contextAbove { return false }
        if frame.minY > buttonFrame.maxY + contextBelow { return false }
        return true
    }
}
