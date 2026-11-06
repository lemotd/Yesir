import AppKit
import ApplicationServices
import CoreGraphics

/// 引擎二：终端里的 CLI 确认提示。
///
/// 终端 AI 工具（Claude Code、Codex CLI、Gemini CLI、aider 等）的确认是纯文本菜单，
/// 没有 AX 按钮可点，只能读文本 + 发按键。
///
/// 典型形态：
/// ```
/// Do you want to make this edit to main.swift?
/// ❯ 1. Yes
///   2. Yes, allow all edits during this session
///   3. No, and tell Claude what to do differently
/// ```
/// 默认光标已经在 Yes 上，发 Return 即可。
///
/// 另一类是 `Continue? (y/n)`，发 `y`。
///
/// 安全约束：按键会进入前台应用，所以只处理前台终端；非前台一律跳过。
enum TerminalPromptEngine {

    /// Return 键
    private static let keyReturn: CGKeyCode = 36
    /// y 键
    private static let keyY: CGKeyCode = 16

    /// 终端 buffer 可能极大，只看末尾这么多字符。
    private static let tailLength = 3000
    /// 提示必须出现在末尾这么多行内，避免匹配到历史回滚里的旧提示。
    private static let tailLines = 24

    /// 单次扫描的墙钟上限（秒）。
    ///
    /// 和 AX 按钮引擎同一个道理：节点预算挡不住"目标进程不回话"，而编排层靠
    /// in-flight 标志防重入，一轮不返回后面每一轮都会被跳过。终端的 AX 树很小，
    /// 正常几十毫秒就读完，1 秒已经是很宽的余量。
    static let scanTimeLimit: CFAbsoluteTime = 1.0

    /// - Parameter deadline: 这一轮必须返回的时刻。传 nil 用 `scanTimeLimit` 现算一个。
    static func scan(
        app: NSRunningApplication,
        rules: RuleSet,
        deadline: CFAbsoluteTime? = nil
    ) -> [AllowCandidate] {
        let pid = app.processIdentifier
        guard pid > 0 else { return [] }
        let deadline = deadline ?? (CFAbsoluteTimeGetCurrent() + scanTimeLimit)

        // 按键只能发给前台应用，其他情况不介入
        guard app.isActive else { return [] }

        let appElement = AX.application(pid: pid)
        guard let focused = AX.attribute(appElement, kAXFocusedWindowAttribute as String) as AXUIElement?
                ?? AX.windows(appElement).first else { return [] }

        guard let text = terminalText(in: focused, deadline: deadline) else { return [] }
        let tail = String(text.suffix(tailLength))
        let lines = tail.components(separatedBy: .newlines)
        let recent = lines.suffix(tailLines).map { $0 }
        let recentText = recent.joined(separator: "\n")

        guard let match = detectPrompt(in: recent) else { return [] }

        let appName = app.localizedName ?? "终端"
        let frame = AX.frame(focused) ?? .zero

        return [AllowCandidate(
            source: .terminal,
            element: nil,
            label: match.label,
            frame: frame,
            contextText: recentText,
            appName: appName,
            bundleID: app.bundleIdentifier,
            pid: pid,
            keystroke: match.keystroke
        )]
    }

    // MARK: - 提示识别

    private struct PromptMatch {
        let label: String
        let keystroke: AllowCandidate.Keystroke
    }

    private static func detectPrompt(in lines: [String]) -> PromptMatch? {
        // 从后往前找，只在最后几行里判断
        let cleaned = lines.map { stripANSI($0).trimmingCharacters(in: .whitespaces) }
                           .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return nil }

        let window = cleaned.suffix(10)
        let joined = window.joined(separator: "\n")
        let lower = joined.lowercased()

        // 形态一：编号菜单，且当前高亮项（❯ / > / •）是 Yes
        for line in window.reversed() {
            let normalized = MatchRules.normalize(line)
            let hasCursor = line.hasPrefix("❯") || line.hasPrefix(">") || line.hasPrefix("▸")
                || line.hasPrefix("●") || line.hasPrefix("•") || line.hasPrefix("→")
            guard hasCursor else { continue }
            if normalized.hasPrefix("yes") || normalized.hasPrefix("allow")
                || normalized.hasPrefix("是") || normalized.hasPrefix("允许") {
                return PromptMatch(
                    label: line.trimmingCharacters(in: .whitespaces),
                    keystroke: .init(virtualKey: keyReturn, name: "Return")
                )
            }
            // 高亮项不是 Yes：说明默认选择是拒绝或其他，不猜
            return nil
        }

        // 形态二：编号菜单但没有可见光标，1 是 Yes 时默认回车就是 Yes
        if let yesLine = window.first(where: { MatchRules.normalize($0).hasPrefix("yes") }),
           window.contains(where: { isQuestionLine($0) }),
           window.contains(where: { MatchRules.normalize($0).hasPrefix("no") }) {
            return PromptMatch(
                label: yesLine.trimmingCharacters(in: .whitespaces),
                keystroke: .init(virtualKey: keyReturn, name: "Return")
            )
        }

        // 形态三：(y/n) 风格。
        //
        // 默认值只体现在大小写上（[Y/n] 默认 yes，[y/N] 默认 no），
        // 所以这里必须拿原始文本判断，不能用已经小写化的 lower。
        let yesNoMarkers = ["[y/n]", "(y/n)", "[y/n/a]", "(y/n/a)", " y/n", "y/n)"]
        if yesNoMarkers.contains(where: { lower.contains($0) }) {
            guard let promptLine = window.last else { return nil }
            let defaultIsYes = joined.contains("[Y/n]")
                || joined.contains("(Y/n)")
                || joined.contains("Y/n)")
            return PromptMatch(
                label: promptLine.trimmingCharacters(in: .whitespaces),
                keystroke: defaultIsYes
                    ? .init(virtualKey: keyReturn, name: "Return")
                    : .init(virtualKey: keyY, name: "y")
            )
        }

        return nil
    }

    private static func isQuestionLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        if lower.contains("?") || line.contains("？") {
            for marker in ["do you want", "would you like", "proceed", "continue", "allow",
                           "approve", "confirm", "是否", "要不要", "允许", "继续"] {
                if lower.contains(marker) { return true }
            }
        }
        return false
    }

    /// 去掉 ANSI 转义序列，AX 读到的终端文本通常已经是纯文本，但 TUI 应用有例外。
    private static func stripANSI(_ s: String) -> String {
        guard s.contains("\u{1B}") else { return s }
        return s.replacingOccurrences(
            of: "\u{1B}\\[[0-9;?]*[a-zA-Z]",
            with: "",
            options: .regularExpression
        )
    }

    // MARK: - 读取终端文本

    private static func terminalText(in window: AXUIElement, deadline: CFAbsoluteTime) -> String? {
        var found: String?
        var budget = AX.ScanBudget(nodes: 260, deadline: deadline)
        findTextArea(window, depth: 0, budget: &budget, result: &found)
        return found
    }

    private static func findTextArea(
        _ element: AXUIElement,
        depth: Int,
        budget: inout AX.ScanBudget,
        result: inout String?
    ) {
        guard depth <= 14, result == nil, budget.consume() else { return }

        let role = AX.role(element)
        if role == "AXTextArea" || role == "AXTextField" {
            if let value = AX.value(element), value.count > 20 {
                result = value
                return
            }
        }

        for child in AX.children(element) {
            findTextArea(child, depth: depth + 1, budget: &budget, result: &result)
            if result != nil || budget.exhausted { return }
        }
    }

    // MARK: - 发送按键

    /// 用 postToPid 定向投递，避免按键跑到别的应用里。
    static func send(_ keystroke: AllowCandidate.Keystroke, to pid: pid_t) -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return false }
        source.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalMouseEvents, .permitLocalKeyboardEvents],
            state: .eventSuppressionStateSuppressionInterval
        )

        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keystroke.virtualKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keystroke.virtualKey, keyDown: false) else {
            return false
        }
        down.flags = []
        up.flags = []
        down.postToPid(pid)
        // 极短的间隔，模拟真实按键
        usleep(12_000)
        up.postToPid(pid)

        // (y/n) 场景大多需要额外一个回车提交
        if keystroke.virtualKey == keyY {
            usleep(30_000)
            if let rDown = CGEvent(keyboardEventSource: source, virtualKey: keyReturn, keyDown: true),
               let rUp = CGEvent(keyboardEventSource: source, virtualKey: keyReturn, keyDown: false) {
                rDown.flags = []
                rUp.flags = []
                rDown.postToPid(pid)
                usleep(12_000)
                rUp.postToPid(pid)
            }
        }
        return true
    }
}
