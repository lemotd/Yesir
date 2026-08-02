import AppKit

/// 安装器配色。品牌色取自 AppIcon 的渐变两端（见 Tools/make-icon.swift），
/// 保证安装器和应用图标看着是一套东西。
enum InstallerTheme {

    static let brandStart = NSColor(srgbRed: 0.36, green: 0.31, blue: 0.92, alpha: 1.0)
    static let brandEnd = NSColor(srgbRed: 0.16, green: 0.60, blue: 0.94, alpha: 1.0)

    static let windowSize = NSSize(width: 520, height: 420)
    static let logoSide: CGFloat = 128
    static let progressWidth: CGFloat = 340
}

/// 窗口背景：毛玻璃之上叠一层顶部往下淡出的品牌色。
/// 只是很轻的一层，用来给纯灰底一点色彩，不抢 logo 的注意力。
final class InstallerBackdropView: NSView {

    override var isOpaque: Bool { false }

    override var allowsVibrancy: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let gradient = NSGradient(colors: [
            InstallerTheme.brandStart.withAlphaComponent(0.18),
            InstallerTheme.brandEnd.withAlphaComponent(0.06),
            NSColor.clear
        ])
        // -90：从上往下
        gradient?.draw(in: bounds, angle: -90)
    }
}
