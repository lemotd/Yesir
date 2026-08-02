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

    /// 按钮的合理尺寸范围，过滤掉隐藏元素和整块面板。
    private static let minButtonSize = CGSize(width: 24, height: 12)
    private static let maxButtonSize = CGSize(width: 420, height: 140)

    /// 已经打开过完整 AX 树的进程。同一个 pid 只需设置一次，重复设置是白花的跨进程调用。
    /// 只在 AutoAllowService 的串行扫描队列上访问。
    private static var fullTreeEnabledPIDs = Set<pid_t>()

    /// 上一次扫描的规模。"识别不到按钮" 有两种完全不同的原因——树里真没有，
    /// 或者根本没扫到那儿——光看结果分不出来，留个计数便于排查。
    struct ScanStats {
        var windows = 0
        var nodes = 0
        var buttons = 0
        var matched = 0
        var budgetExhausted = false
    }
    private(set) static var lastScanStats = ScanStats()

    static func scan(app: NSRunningApplication, rules: RuleSet) -> [AllowCandidate] {
        let pid = app.processIdentifier
        guard pid > 0 else { return [] }

        let appElement = AX.application(pid: pid)

        // Electron / Chromium 应用要先要求完整 AX 树，否则只能读到原生外壳，
        // 网页里的按钮一个都看不见。设置后目标进程需要一点时间构建，
        // 本轮可能还是空的，下一轮就有了。
        if !fullTreeEnabledPIDs.contains(pid) {
            fullTreeEnabledPIDs.insert(pid)
            // 集合只增不减会随着应用反复启停慢慢变大，攒到一定数量整体清空重来，
            // 代价只是多设一次属性。
            if fullTreeEnabledPIDs.count > 64 {
                fullTreeEnabledPIDs = [pid]
            }
            if AX.enableFullTree(appElement) {
                ActivityLog.shared.log(
                    "已为 \(app.localizedName ?? "未知应用") 打开完整辅助功能树（Electron 应用需要）",
                    level: .info
                )
            }
        }

        let windows = AX.windows(appElement).filter { !AX.isMinimized($0) }
        lastScanStats = ScanStats(windows: windows.count)
        guard !windows.isEmpty else { return [] }

        let appName = app.localizedName ?? "未知应用"
        let bundleID = app.bundleIdentifier

        var buttons: [AXUIElement] = []
        var budget = nodeBudget

        for window in windows {
            // 有 sheet 时优先只看 sheet，命中率更高也更安全
            let sheets: [AXUIElement] = AX.attribute(window, "AXSheets") ?? []
            let roots = sheets.isEmpty ? [window] : sheets
            for root in roots {
                collectButtons(root, depth: 0, budget: &budget, into: &buttons)
                if budget <= 0 { break }
            }
            if budget <= 0 { break }
        }

        lastScanStats.nodes = nodeBudget - budget
        lastScanStats.buttons = buttons.count
        lastScanStats.budgetExhausted = budget <= 0

        if budget <= 0 {
            // 预算耗尽意味着这棵树没走完，可能漏掉按钮。静默失败会让人以为
            // "识别不到" 是匹配规则的问题，实际是扫描根本没到那儿。
            ActivityLog.shared.log(
                "\(appName) 的界面元素超出单次扫描预算（\(nodeBudget)），本轮可能有遗漏",
                level: .warn
            )
        }

        guard !buttons.isEmpty else { return [] }

        var candidates: [AllowCandidate] = []
        for button in buttons {
            guard let title = buttonLabel(button),
                  MatchRules.isAllowTitle(title, phrases: rules.allowPhrases) else { continue }
            guard AX.isEnabled(button) else { continue }
            guard let frame = AX.frame(button), isReasonableButton(frame) else { continue }

            let context = dialogContext(for: button)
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
        lastScanStats.matched = candidates.count
        return candidates
    }

    // MARK: - 遍历

    private static func collectButtons(
        _ element: AXUIElement,
        depth: Int,
        budget: inout Int,
        into result: inout [AXUIElement]
    ) {
        guard budget > 0, depth <= maxDepth else { return }
        budget -= 1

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
            if budget <= 0 { return }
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
    private static func dialogContext(for button: AXUIElement) -> String {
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
        var budget = 600
        collectText(scope, depth: 0, budget: &budget, near: buttonFrame, into: &texts)
        return texts.joined(separator: " ")
    }

    private static func collectText(
        _ element: AXUIElement,
        depth: Int,
        budget: inout Int,
        near buttonFrame: CGRect?,
        into result: inout [String]
    ) {
        guard budget > 0, depth <= 14 else { return }
        budget -= 1

        let text = AX.allText(element)
        if !text.isEmpty, isNearButton(element, buttonFrame: buttonFrame) {
            result.append(text)
        }

        for child in AX.children(element) {
            collectText(child, depth: depth + 1, budget: &budget, near: buttonFrame, into: &result)
            if budget <= 0 { return }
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
