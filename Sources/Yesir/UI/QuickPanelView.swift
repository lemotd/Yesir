import SwiftUI

/// 状态栏快捷面板：图标 + 标题 + 说明 + 右侧开关的单列列表。
///
/// 取代原来那份塞满缩进文字和子菜单的 NSMenu：
/// 每个功能一行，状态写在标题下面，次要入口收进底部工具条。
struct QuickPanelView: View {

    @ObservedObject var model: QuickPanelModel

    static let width: CGFloat = 300

    /// 倒计时条的尺寸。胶囊行 21（11pt 文字实测 14 + 上下内边距 3.5×2）。
    ///
    /// 上边距不能省：功能行的 hover 填充正好铺到行的下边界，胶囊紧贴着它起步，
    /// 看着就是粘在一起的。留出这一段，填充和胶囊之间才有间隙。
    ///
    /// 总高度要给 StatusBarController 用：它按"展开比例 × 这个高度"算面板该多高。
    /// 动画期间不能每帧去量尺寸 —— 视图那时每帧都是失效状态，量一次就等于多做
    /// 一轮完整布局，实测会把 120Hz 的动画拖到 30fps。
    static let autoOffBarRowHeight: CGFloat = 21
    static let autoOffBarTopInset: CGFloat = 7
    static let autoOffBarBottomInset: CGFloat = 10
    static var autoOffBarHeight: CGFloat {
        autoOffBarTopInset + autoOffBarRowHeight + autoOffBarBottomInset
    }

    var body: some View {
        VStack(spacing: 0) {
            content
                // 必须按理想高度布局，不能跟着窗口走。
                //
                // 面板的行是 minHeight 的弹性行：窗口一旦矮于内容（高度动画中途、
                // 或者尺寸还没对齐时），行会被压扁，整列内容跟着变形。钉死成理想
                // 高度之后，多出来的部分由 popover 裁掉，行不会变形。
                .fixedSize(horizontal: false, vertical: true)

            // 高度动画期间窗口和内容会差几个像素。这个 Spacer 把差额吃到底部，
            // 内容始终钉在顶部 —— 没有它，内容会在窗口里居中，所有行跟着上下挪。
            //
            // 它还决定了 StatusBarController 量尺寸的方式：不能换成
            // .frame(maxHeight: .infinity, alignment: .top)，那样 sizeThatFits
            // 会把提议原样吐回来（实测 1.8e308）。
            Spacer(minLength: 0)
        }
        .frame(width: Self.width)
    }

    private var content: some View {
        VStack(spacing: 0) {
            header
            divider

            if model.needsAccessibility {
                warningRow(
                    title: "辅助功能未授权",
                    subtitle: "自动同意 AI 授权与清洁键盘需要它",
                    action: model.openAccessibilitySettings
                )
                divider
            }

            if model.needsScreenRecording {
                warningRow(
                    title: "屏幕录制未授权",
                    subtitle: "OCR 引擎当前不会生效",
                    action: model.openScreenRecordingSettings
                )
                divider
            }

            autoAllowRow
            divider

            keepAwakeRow
            divider

            cleaningRow
            divider

            launchAtLoginRow

            // 始终在树里，靠自己的展开比例决定高度 —— 和倒计时条同理：
            // 若由这里的 if 决定存不存在，每帧都要重算整个面板的 body。
            LogSection(bars: model.bars, model: model)

            divider
            footer
        }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(spacing: 11) {
            Image(systemName: "hand.thumbsup.fill")
                .font(.system(size: 19))
                .foregroundStyle(Color.accentColor)
                .frame(width: 22)
            Text("Yesir")
                .font(.system(size: 15, weight: .semibold))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    // MARK: - 各功能行

    private var autoAllowRow: some View {
        VStack(spacing: 0) {
            PanelRow(
                symbol: model.autoAllowOn ? "checkmark.shield.fill" : "checkmark.shield",
                title: "自动同意 AI 授权",
                subtitle: model.autoAllowSubtitle,
                isOn: model.autoAllowOn,
                onTitleTap: model.toggleAutoAllow
            ) {
                switchControl(isOn: model.autoAllowOn, action: model.toggleAutoAllow)
            }

            AutoOffBar(
                bars: model.bars,
                fraction: \.autoAllowFraction,
                selected: model.autoAllowAutoOffMinutes,
                onSelect: model.setAutoAllowAutoOff
            )
        }
    }

    private var keepAwakeRow: some View {
        VStack(spacing: 0) {
            PanelRow(
                symbol: model.keepAwakeOn ? "sun.max.fill" : "sun.max",
                title: "保持亮屏",
                subtitle: model.keepAwakeSubtitle,
                isOn: model.keepAwakeOn,
                onTitleTap: model.toggleKeepAwake
            ) {
                switchControl(isOn: model.keepAwakeOn, action: model.toggleKeepAwake)
            }

            AutoOffBar(
                bars: model.bars,
                fraction: \.keepAwakeFraction,
                selected: model.keepAwakeAutoOffMinutes,
                onSelect: model.setKeepAwakeAutoOff
            )
        }
    }

    private var cleaningRow: some View {
        PanelRow(
            symbol: model.cleaningOn ? "keyboard.fill" : "keyboard",
            title: "清洁键盘",
            subtitle: model.cleaningSubtitle,
            isOn: model.cleaningOn,
            onTitleTap: model.toggleCleaning
        ) {
            switchControl(isOn: model.cleaningOn, action: model.toggleCleaning)
        }
    }

    private var launchAtLoginRow: some View {
        PanelRow(
            symbol: "arrow.up.forward.app",
            title: "开机启动",
            subtitle: model.launchAtLoginSubtitle,
            isOn: model.launchAtLoginOn,
            onTitleTap: model.toggleLaunchAtLogin
        ) {
            switchControl(isOn: model.launchAtLoginOn, action: model.toggleLaunchAtLogin)
        }
    }

    private func warningRow(title: String, subtitle: String, action: @escaping () -> Void) -> some View {
        PanelRow(
            symbol: "exclamationmark.triangle.fill",
            title: title,
            subtitle: subtitle,
            tint: .orange,
            isOn: true,
            onTitleTap: action
        ) {
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .onTapGesture(perform: action)
        }
    }

    // MARK: - 底部工具条

    private var footer: some View {
        HStack(spacing: 0) {
            PanelIconButton(
                symbol: "clock.arrow.circlepath",
                help: "最近动作",
                isActive: model.showsLog
            ) {
                // 不用 withAnimation：展开动画由 StatusBarController 逐帧驱动，
                // 内容高度和窗口高度得由同一个值算出来（见 AutoOffBarState）。
                model.showsLog.toggle()
            }

            Spacer(minLength: 0)

            // 有新版本时在「设置…」上点个红点：更新入口在设置的「关于」页里，
            // 不弹窗、不占一整行，面板的三个功能开关仍然是主角。
            PanelTextButton(
                title: "设置…",
                showsBadge: model.hasUpdateBadge,
                action: model.openSettings
            )

            Spacer(minLength: 0)

            PanelIconButton(symbol: "power", help: "退出 Yesir", action: model.quit)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    // MARK: - 组件

    private var divider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.08))
            .frame(height: 1)
    }

    private func switchControl(isOn: Bool, action: @escaping () -> Void) -> some View {
        Toggle("", isOn: Binding(get: { isOn }, set: { _ in action() }))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
    }
}

// MARK: - 单行

/// 一行 = 左侧图标 + 标题/说明两行文字 + 右侧控件。
/// 点标题区等于点右边的开关；开关自己的点击不会穿透到标题区。
private struct PanelRow<Accessory: View>: View {

    let symbol: String
    let title: String
    let subtitle: String
    var tint: Color?
    let isOn: Bool
    let onTitleTap: (() -> Void)?
    @ViewBuilder let accessory: () -> Accessory

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 11) {
            HStack(spacing: 11) {
                Image(systemName: symbol)
                    .font(.system(size: 15))
                    .foregroundStyle(tint ?? (isOn ? Color.accentColor : Color.secondary))
                    .frame(width: 22, height: 20)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .onTapGesture { onTitleTap?() }

            accessory()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(minHeight: 42)
        .background(hovering ? Color.primary.opacity(0.07) : Color.clear)
        .onHover { hovering = $0 }
    }
}

// MARK: - 最近动作

/// 底部"最近动作"区，展开比例由 StatusBarController 逐帧驱动。
///
/// 高度分三种情形：
/// - 动画中（`logHeight > 0`）：按"量好的高度 × 比例"，窗口那边用的是同一个式子；
/// - 展开到位：交回内容自己撑，这样期间新来的日志能把面板顶高；
/// - 收起到位：0 高。
///
/// 只观察 `bars` 不观察整个 model 的理由同 `AutoOffBar`：比例每帧都变。
private struct LogSection: View {

    @ObservedObject var bars: AutoOffBarState
    @ObservedObject var model: QuickPanelModel

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 1)
            LogSectionContent(entries: model.logEntries, onClear: model.clearLog)
        }
        .frame(height: height, alignment: .top)
        .opacity(bars.logFraction > 0.001 ? 1 : 0)
        .clipped()
        .allowsHitTesting(bars.logFraction > 0.99)
        .accessibilityHidden(bars.logFraction < 0.99)
    }

    /// nil 表示交给内容自己撑开。
    private var height: CGFloat? {
        if bars.logHeight > 0 { return bars.logHeight * bars.logFraction }
        return bars.logFraction > 0.5 ? nil : 0
    }
}

/// 「最近动作」的内容本体。单独一个类型是为了能脱离面板单独量高度 ——
/// 见 `QuickPanelView.logSectionHeight(entries:)`。
private struct LogSectionContent: View {

    let entries: [ActivityLog.Entry]
    let onClear: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("最近动作")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !entries.isEmpty {
                    PanelChip(title: "清空", action: onClear)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 9)
            .padding(.bottom, 5)

            if entries.isEmpty {
                Text("暂无记录")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                        Text(entry.displayText)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 9)
            }
        }
    }
}

extension QuickPanelView {

    /// 量「最近动作」完全展开时占多高（含它上方那条分隔线）。
    ///
    /// 为什么要单独量：这一段的高度取决于记录条数，不是常数。而且不能靠"改一下
    /// @Published 再 sizeThatFits" —— 实测同一个 runloop 回合里改完立刻量，拿到的
    /// 还是旧布局，量出来的增量是 0。所以这里临时搭一个只装这段内容的
    /// hosting controller，它的布局只取决于传进去的参数，量一次就准。
    static func logSectionHeight(entries: [ActivityLog.Entry]) -> CGFloat {
        let host = NSHostingController(
            rootView: LogSectionContent(entries: entries, onClear: {})
        )
        host.sizingOptions = []
        let fitted = host.sizeThatFits(in: NSSize(width: width, height: 0))
        return (fitted.height + 1).rounded()
    }
}

// MARK: - 倒计时

/// 功能行下方的倒计时档位，只在功能开着时露出 —— 关着的时候选"多久以后关"没有意义。
///
/// 左侧缩进对齐上一行的标题文字，读作"这一行从属于上面那个开关"；
/// 具体还剩多久由那一行的副标题显示，这里只负责选档位。
private struct AutoOffBar: View {

    /// 展开比例由 StatusBarController 逐帧驱动，这里不做动画。
    ///
    /// 只观察这个小对象、不观察整个 model：比例每帧都变，若牵动整个面板的 body
    /// 重算，帧率会掉到 30fps（实测每帧同步耗时 14–23ms）。
    @ObservedObject var bars: AutoOffBarState
    let fraction: KeyPath<AutoOffBarState, CGFloat>
    let selected: Int
    let onSelect: (Int) -> Void

    var body: some View {
        chips
            .frame(height: QuickPanelView.autoOffBarRowHeight)
            // 左侧留出和上一行标题同宽的缩进：14（行左边距）+ 22（图标列）+ 11（间距）
            .padding(.leading, 47)
            .padding(.trailing, 14)
            .padding(.top, QuickPanelView.autoOffBarTopInset)
            .padding(.bottom, QuickPanelView.autoOffBarBottomInset)
            // 高度必须严格等于"比例 × 总高度"：StatusBarController 就是按这个
            // 关系算窗口高度的，两边对不上就会看到内容和窗口边缘错位
            .frame(height: QuickPanelView.autoOffBarHeight * value, alignment: .top)
            .opacity(Double(value))
            .clipped()
            // 没完全展开时别让它被点到、也别被读屏念出来
            .allowsHitTesting(value > 0.99)
            .accessibilityHidden(value < 0.99)
    }

    private var value: CGFloat { bars[keyPath: fraction] }

    private var chips: some View {
        HStack(spacing: 6) {
            ForEach(AutoOffTimer.options, id: \.self) { minutes in
                AutoOffChip(
                    title: AutoOffTimer.shortTitle(forMinutes: minutes),
                    isSelected: minutes == selected
                ) {
                    onSelect(minutes)
                }
            }
            Spacer(minLength: 0)
        }
        .help("倒计时结束后自动关闭这个功能")
    }
}

private struct AutoOffChip: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                // 字重不随选中变化：变了文字宽度也变，一排胶囊会跟着挪位
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isSelected ? Color.white : Color.primary.opacity(0.8))
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(Capsule().fill(background))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    private var background: Color {
        if isSelected { return .accentColor }
        return Color.primary.opacity(hovering ? 0.18 : 0.08)
    }
}

// MARK: - 小控件

private struct PanelChip: View {
    let title: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.primary.opacity(hovering ? 0.22 : 0.12)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct PanelIconButton: View {
    let symbol: String
    let help: String
    var isActive = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                .frame(width: 30, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(hovering ? 0.1 : 0))
                )
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

private struct PanelTextButton: View {
    let title: String
    var showsBadge = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(hovering ? 0.1 : 0))
                )
                .contentShape(RoundedRectangle(cornerRadius: 6))
                // 红点挂在文字右上角外侧，不挤占按钮本身的尺寸，底栏布局不变
                .overlay(alignment: .topTrailing) {
                    if showsBadge {
                        BadgeDot().offset(x: 1, y: -1)
                    }
                }
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(showsBadge ? "有新版本，在「关于」里更新" : "")
    }
}
