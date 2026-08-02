import Foundation
import ApplicationServices
import CoreGraphics

/// Accessibility API 的轻量封装。
///
/// 所有读取都带超时保护：目标进程卡住时 AX 调用会阻塞调用线程，
/// 没有超时的话扫描循环会被拖死。
enum AX {

    /// AX 消息超时（秒）。宁可读不到，也不能卡住扫描。
    static let messagingTimeout: Float = 0.25

    static func application(pid: pid_t) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        return element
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
        AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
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
