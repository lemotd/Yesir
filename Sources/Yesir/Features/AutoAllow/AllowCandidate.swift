import Foundation
import ApplicationServices
import CoreGraphics

/// 一个待自动确认的目标。
struct AllowCandidate {
    enum Source: String {
        case accessibility = "AX"
        case terminal = "终端"
        case ocr = "OCR"
    }

    let source: Source
    /// AX 引擎下可直接 press 的元素
    let element: AXUIElement?
    /// 按钮标题 / 匹配到的文本
    let label: String
    /// 屏幕坐标（OCR 引擎点击用）
    let frame: CGRect
    /// 弹窗上下文文本，用于危险词判定
    let contextText: String
    let appName: String
    let bundleID: String?
    let pid: pid_t
    /// 终端引擎要发送的按键
    let keystroke: Keystroke?

    struct Keystroke {
        let virtualKey: CGKeyCode
        let name: String
    }

    /// 去重签名：同一个按钮在冷却期内不重复处理。
    var signature: String {
        let x = Int(frame.origin.x / 8)
        let y = Int(frame.origin.y / 8)
        return "\(pid)|\(source.rawValue)|\(MatchRules.normalize(label))|\(x),\(y)"
    }

    var displayTarget: String {
        "\(appName) → 「\(label)」"
    }

    /// 处理顺序，数值小的先来。一轮只动一个按钮，所以排在后面的等于这轮不处理。
    ///
    /// 两条取舍：
    /// - AX 优于终端优于 OCR。AXPress 直接命中那个按钮，不移光标、不怕遮挡；
    ///   OCR 只认识屏幕上的字，分不清按钮和标签，还得靠合成点击去撞坐标。
    /// - 只授权一次的按钮优于永久授权的按钮。两个都在的时候，点保守的那个。
    var priority: Int {
        let sourceRank: Int
        switch source {
        case .accessibility: sourceRank = 0
        case .terminal: sourceRank = 10
        case .ocr: sourceRank = 20
        }
        return sourceRank + (MatchRules.isPersistentGrant(label) ? 5 : 0)
    }
}
