import SwiftUI

/// 状态栏快捷面板：图标 + 标题 + 说明 + 右侧开关的单列列表。
///
/// 取代原来那份塞满缩进文字和子菜单的 NSMenu：
/// 每个功能一行，状态写在标题下面，次要入口收进底部工具条。
struct QuickPanelView: View {

    @ObservedObject var model: QuickPanelModel

    private let panelWidth: CGFloat = 300

    var body: some View {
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

            if model.showsLog {
                divider
                logSection
            }

            divider
            footer
        }
        .frame(width: panelWidth)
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
        PanelRow(
            symbol: model.autoAllowOn ? "checkmark.shield.fill" : "checkmark.shield",
            title: "自动同意 AI 授权",
            subtitle: model.autoAllowSubtitle,
            isOn: model.autoAllowOn,
            onTitleTap: model.toggleAutoAllow
        ) {
            switchControl(isOn: model.autoAllowOn, action: model.toggleAutoAllow)
        }
    }

    private var keepAwakeRow: some View {
        PanelRow(
            symbol: model.keepAwakeOn ? "sun.max.fill" : "sun.max",
            title: "保持亮屏",
            subtitle: model.keepAwakeSubtitle,
            isOn: model.keepAwakeOn,
            onTitleTap: model.toggleKeepAwake
        ) {
            switchControl(isOn: model.keepAwakeOn, action: model.toggleKeepAwake)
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

    // MARK: - 最近动作

    private var logSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("最近动作")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !model.logEntries.isEmpty {
                    PanelChip(title: "清空", action: model.clearLog)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 9)
            .padding(.bottom, 5)

            if model.logEntries.isEmpty {
                Text("暂无记录")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(model.logEntries.enumerated()), id: \.offset) { _, entry in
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

    // MARK: - 底部工具条

    private var footer: some View {
        HStack(spacing: 0) {
            PanelIconButton(
                symbol: "clock.arrow.circlepath",
                help: "最近动作",
                isActive: model.showsLog
            ) {
                withAnimation(.easeOut(duration: 0.15)) { model.showsLog.toggle() }
            }

            Spacer(minLength: 0)

            PanelTextButton(title: "设置…", action: model.openSettings)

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
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
