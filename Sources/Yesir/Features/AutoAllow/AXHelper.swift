import Foundation
import ApplicationServices
import CoreGraphics

/// Accessibility API 的轻量封装。
///
/// 所有读取都带超时保护：目标进程卡住时 AX 调用会阻塞调用线程，
/// 没有超时的话扫描循环会被拖死。
enum AX {

    /// AX 读取的消息超时（秒）。宁可读不到，也不能卡住扫描。
    static let messagingTimeout: Float = 0.25

    /// 执行动作（AXPress）的超时，比读取宽得多。
    ///
    /// Electron 应用处理一次点击经常要几百毫秒才返回，按读取的尺度掐掉会把
    /// 已经生效的点击判成失败：日志里报"上次似乎没生效"，冷却过后还会再点一次。
    static let actionTimeout: Float = 2.0

    /// 把超时装成本进程的全局默认值。幂等，重复调用只实际生效一次。
    ///
    /// 必须设在 system-wide 元素上。`AXUIElementSetMessagingTimeout` 的头文件写明
    /// "Setting the timeout on another accessibility object sets it only for that object"
    /// —— 设在 app 元素上只管 app 元素自己，从它读出来的窗口、分组、按钮全都回落到
    /// 全局默认值（数秒级）。而扫描里几乎所有调用都发生在这些子元素上，
    /// 所以只设 app 元素等于没有超时保护：目标应用卡一下，整轮扫描跟着卡住。
    @discardableResult
    static func installGlobalTimeout() -> Bool { globalTimeoutInstalled }

    private static let globalTimeoutInstalled: Bool = {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), messagingTimeout) == .success
    }()

    static func application(pid: pid_t) -> AXUIElement {
        installGlobalTimeout()
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        return element
    }

    /// 一次 AX 遍历的止损额度：节点数和墙钟时间，谁先到算谁。
    ///
    /// 两道闸挡的是两种不同的情况。节点数挡"树太大"——IDE 的 AX 树上万节点，
    /// 走到底比扫描间隔还长。时间挡"树不回话"——目标进程忙起来时每个调用都要
    /// 耗到超时才返回，几百个节点就够把一轮拖到分钟级，而编排层靠 in-flight
    /// 标志防重入，一轮不回来后面每一轮都被跳过，功能就这么悄悄死掉。
    struct ScanBudget {
        var nodes: Int
        let deadline: CFAbsoluteTime
        private(set) var timedOut = false

        var exhausted: Bool { nodes <= 0 || timedOut }

        /// 消耗一个节点，返回是否还能继续往下走。
        mutating func consume() -> Bool {
            guard !exhausted else { return false }
            nodes -= 1
            // 每 8 个节点看一次表。单次 AX 调用最长 0.25 秒，所以最坏情况下
            // 超出截止时间约 2 秒就会停——比每个节点都取一次时间便宜，
            // 又不至于像 64 个节点看一次那样最坏能超出十几秒。
            if nodes & 0x7 == 0, CFAbsoluteTimeGetCurrent() > deadline {
                timedOut = true
                return false
            }
            return true
        }
    }

    static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
            return nil
        }
        return value as? T
    }

    static func stringAttribute(_ element: AXUIElement, _ name: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success,
              let value else { return nil }
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        // AXValue / AXUIElement 之类的类型直接忽略
        return nil
    }

    static func children(_ element: AXUIElement) -> [AXUIElement] {
        attribute(element, kAXChildrenAttribute as String) ?? []
    }

    static func windows(_ element: AXUIElement) -> [AXUIElement] {
        attribute(element, kAXWindowsAttribute as String) ?? []
    }

    /// 窗口是否已最小化。最小化窗口里的按钮点不到，扫它纯属浪费预算。
    static func isMinimized(_ element: AXUIElement) -> Bool {
        (attribute(element, kAXMinimizedAttribute as String) as Bool?) ?? false
    }

    /// 让 Chromium / Electron 应用构建完整的 Accessibility 树。
    ///
    /// Chromium 出于性能考虑默认只暴露原生窗口外壳，网页内容的 AX 节点要等
    /// "有辅助技术在用" 才按需构建。实测 Kiro：不设这个属性时只能读到 503 个节点、
    /// 深度 8，设置后是 6400 节点、深度 37——所有审批按钮都在后者里。
    ///
    /// 这是 Chromium 专有属性（`AXManualAccessibility`），VoiceOver 之外的辅助工具
    /// 都靠它。对非 Chromium 应用设置会直接失败，没有副作用，所以不必先判断应用类型。
    @discardableResult
    static func enableFullTree(_ appElement: AXUIElement) -> Bool {
        AXUIElementSetAttributeValue(
            appElement,
            "AXManualAccessibility" as CFString,
            kCFBooleanTrue
        ) == .success
    }

    static func role(_ element: AXUIElement) -> String? {
        stringAttribute(element, kAXRoleAttribute as String)
    }

    static func subrole(_ element: AXUIElement) -> String? {
        stringAttribute(element, kAXSubroleAttribute as String)
    }

    static func title(_ element: AXUIElement) -> String? {
        stringAttribute(element, kAXTitleAttribute as String)
    }

    static func value(_ element: AXUIElement) -> String? {
        stringAttribute(element, kAXValueAttribute as String)
    }

    static func descriptionText(_ element: AXUIElement) -> String? {
        stringAttribute(element, kAXDescriptionAttribute as String)
    }

    static func help(_ element: AXUIElement) -> String? {
        stringAttribute(element, kAXHelpAttribute as String)
    }

    static func isEnabled(_ element: AXUIElement) -> Bool {
        // 读不到时按"可用"处理：很多自绘控件不实现这个属性
        (attribute(element, kAXEnabledAttribute as String) as Bool?) ?? true
    }

    static func frame(_ element: AXUIElement) -> CGRect? {
        guard let posValue = attribute(element, kAXPositionAttribute as String) as AXValue?,
              let sizeValue = attribute(element, kAXSizeAttribute as String) as AXValue? else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posValue, .cgPoint, &point),
              AXValueGetValue(sizeValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }

    static func actions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success,
              let array = names as? [String] else { return [] }
        return array
    }

    /// 触发按钮的 AXPress。相比合成鼠标点击，这不会移动光标、不受窗口遮挡影响。
    @discardableResult
    static func press(_ element: AXUIElement) -> Bool {
        // 这一下只做一次，等得起；超时按动作的尺度给，别和读取共用 0.25 秒
        AXUIElementSetMessagingTimeout(element, actionTimeout)
        return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    /// 元素上所有能读到的文字，用于危险词扫描。
    static func allText(_ element: AXUIElement) -> String {
        var parts: [String] = []
        if let t = title(element) { parts.append(t) }
        if let v = value(element) { parts.append(v) }
        if let d = descriptionText(element) { parts.append(d) }
        if let h = help(element) { parts.append(h) }
        return parts.joined(separator: " ")
    }
}
