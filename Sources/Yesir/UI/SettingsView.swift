import AppKit
import SwiftUI

/// 把 Preferences 暴露成 SwiftUI 可绑定的对象。
final class SettingsModel: ObservableObject {

    private let prefs = Preferences.shared

    // 自动同意 AI 授权
    @Published var scanInterval: Double
    @Published var restrictToWhitelist: Bool
    @Published var maxClicksPerMinute: Double
    @Published var requireFrontmost: Bool
    @Published var playSound: Bool
    @Published var whitelistText: String
    @Published var allowPhrasesText: String
    @Published var dangerPhrasesText: String

    // 清洁键盘
    @Published var escapeCount: Double
    @Published var autoExitMinutes: Double
    @Published var blockTrackpad: Bool

    init() {
        scanInterval = prefs.autoAllowScanInterval
        restrictToWhitelist = prefs.autoAllowRestrictToWhitelist
        maxClicksPerMinute = Double(prefs.autoAllowMaxClicksPerMinute)
        requireFrontmost = prefs.autoAllowRequireFrontmost
        playSound = prefs.autoAllowPlaySound
        whitelistText = prefs.autoAllowWhitelist.joined(separator: "\n")
        allowPhrasesText = prefs.autoAllowPhrases.joined(separator: "\n")
        dangerPhrasesText = prefs.autoAllowDangerPhrases.joined(separator: "\n")

        escapeCount = Double(prefs.keyboardCleaningEscapeCount)
        autoExitMinutes = Double(prefs.keyboardCleaningAutoExitMinutes)
        blockTrackpad = prefs.keyboardCleaningBlockTrackpad
    }

    /// 保存并让相关服务重新应用配置。
    func save() {
        prefs.autoAllowScanInterval = scanInterval
        prefs.autoAllowRestrictToWhitelist = restrictToWhitelist
        // 滑块回写的是浮点，直接 Int() 截断会因为浮点误差少 1，先四舍五入
        prefs.autoAllowMaxClicksPerMinute = Int(maxClicksPerMinute.rounded())
        prefs.autoAllowRequireFrontmost = requireFrontmost
        prefs.autoAllowPlaySound = playSound
        prefs.autoAllowWhitelist = Self.lines(whitelistText)
        prefs.autoAllowPhrases = Self.lines(allowPhrasesText)
        prefs.autoAllowDangerPhrases = Self.lines(dangerPhrasesText)

        prefs.keyboardCleaningEscapeCount = Int(escapeCount.rounded())
        prefs.keyboardCleaningAutoExitMinutes = Int(autoExitMinutes.rounded())
        prefs.keyboardCleaningBlockTrackpad = blockTrackpad

        AutoAllowService.shared.reapplyIfActive()
    }

    func resetRules() {
        prefs.resetAutoAllowRules()
        whitelistText = prefs.autoAllowWhitelist.joined(separator: "\n")
        allowPhrasesText = prefs.autoAllowPhrases.joined(separator: "\n")
        dangerPhrasesText = prefs.autoAllowDangerPhrases.joined(separator: "\n")
    }

    private static func lines(_ text: String) -> [String] {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

// MARK: - 设置窗口

/// 左侧分类 + 右侧卡片式表单。
///
/// 侧边栏只放三个功能。「匹配规则」是「自动同意」的子页，从那一页的下钻卡片进入，
/// 靠标题上方的返回链接退回；它不在侧边栏占位，避免被当成第四个独立功能。
///
/// 名单单独成页的原因：三份名单都是多行文本，塞回「自动同意」页会让那一页滚不完。
/// 独立成页后用分段控件一次只显示一份，编辑区能占满整页。
struct SettingsView: View {

    @ObservedObject var model: SettingsModel
    var onClose: () -> Void

    @ObservedObject private var updates = UpdateService.shared

    @State private var tab: SettingsTab = .autoAllow
    @State private var ruleList: RuleList = .whitelist
    @State private var confirmingReset = false
    @State private var hasAccessibility = PermissionManager.hasAccessibility
    @State private var hasScreenRecording = PermissionManager.hasScreenRecording

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detail
        }
        // 高度按内容最多的「自动同意」页定：说明卡片都改成常显后，
        // 540 会把「检测引擎」整张卡挤到折叠线以下，那就白常显了。
        .frame(width: 700, height: 640)
        .onAppear(perform: refreshPermissions)
        .alert("恢复默认规则？", isPresented: $confirmingReset) {
            Button("取消", role: .cancel) {}
            Button("恢复", role: .destructive) { model.resetRules() }
        } message: {
            Text("应用白名单、确认按钮文案、危险词三份名单都会还原成内置内容，你的改动会丢失。")
        }
    }

    private func refreshPermissions() {
        hasAccessibility = PermissionManager.hasAccessibility
        hasScreenRecording = PermissionManager.hasScreenRecording
    }

    // MARK: - 侧边栏

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(SettingsTab.sidebarItems) { item in
                SidebarRow(
                    title: item.title,
                    symbol: item.symbol,
                    // 在「匹配规则」子页时高亮它所属的「自动同意」，
                    // 侧边栏始终指示当前所在的功能，点一下即可返回上一层
                    isSelected: tab.sidebarOwner == item,
                    // 有新版本时在「关于」上点个红点，告诉用户该进去看看
                    showsBadge: item == .about && updates.hasUnseenUpdate
                ) {
                    tab = item
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 12)
        .frame(width: 168)
    }

    // MARK: - 右侧内容

    private var detail: some View {
        VStack(spacing: 0) {
            Group {
                switch tab {
                case .autoAllow: scrollable { autoAllowPage }
                case .rules:     rulesPage.padding(18)
                case .cleaning:  scrollable { cleaningPage }
                case .about:     scrollable { aboutPage }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Divider()
            footer
        }
    }

    /// 表单页统一的滚动容器。「匹配规则」页里有 TextEditor，不能嵌在滚动视图里，所以单独处理。
    private func scrollable<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                content()
            }
            .padding(18)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if tab == .rules {
                Button("恢复默认规则") { confirmingReset = true }
            }
            Spacer(minLength: 0)
            if tab.hasEditableSettings {
                Text("改动在关闭设置后生效")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Button("完成") {
                model.save()
                onClose()
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - 自动同意 AI 授权

    private var autoAllowPage: some View {
        Group {
            PageHeader(
                title: "自动同意 AI 授权",
                subtitle: "识别 AI 工具的授权弹窗并替你点确认。"
            )

            if !hasAccessibility {
                NoticeBanner(
                    text: "缺少辅助功能权限，这项功能无法工作。",
                    actionTitle: "去授权",
                    action: PermissionManager.openAccessibilitySettings
                )
            }

            SettingsCard("生效范围") {
                RadioRow(title: "仅白名单应用（推荐）", isSelected: model.restrictToWhitelist) {
                    model.restrictToWhitelist = true
                }
                RadioRow(title: "除系统安全窗口外的全部应用", isSelected: !model.restrictToWhitelist) {
                    model.restrictToWhitelist = false
                }

                CardDivider()

                ToggleRow(title: "只处理前台应用", isOn: $model.requireFrontmost)
            }

            // 白名单和危险词都在「匹配规则」页，这里给个下钻入口，
            // 顺带说明那一页是从属于本功能的，不是另一个独立功能。
            DrillDownCard(symbol: SettingsTab.rules.symbol, title: "匹配规则") {
                tab = .rules
            }

            SettingsCard("频率") {
                SliderRow(
                    title: "扫描间隔",
                    value: $model.scanInterval,
                    range: 0.3...5.0,
                    step: 0.1,
                    readout: String(format: "%.1f 秒", model.scanInterval)
                )
                SliderRow(
                    title: "每分钟上限",
                    value: $model.maxClicksPerMinute,
                    range: 1...120,
                    step: 1,
                    readout: "\(Int(model.maxClicksPerMinute)) 次"
                )

                CardDivider()

                ToggleRow(title: "自动确认时播放提示音", isOn: $model.playSound)
            }

            SettingsCard("检测引擎") {
                BulletList(items: [
                    "AX 按钮：系统原生弹窗，以及 VS Code / Cursor 等 Electron 应用",
                    "终端提示：Claude Code、Codex CLI 等命令行工具",
                    "OCR 识别：前两者都没命中时兜底，需要屏幕录制权限，点击时鼠标会短暂移动"
                ])

                if !hasScreenRecording {
                    Footnote(
                        "屏幕录制未授权，OCR 引擎会自动跳过，另外两个照常工作。",
                        tint: .orange,
                        symbol: "exclamationmark.triangle.fill"
                    )
                }
            }
        }
    }

    // MARK: - 匹配规则

    private var rulesPage: some View {
        VStack(alignment: .leading, spacing: 12) {
            PageHeader(
                title: "匹配规则",
                backTitle: "自动同意 AI 授权",
                onBack: { tab = .autoAllow }
            )

            Picker("", selection: $ruleList) {
                ForEach(RuleList.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            // 固定高度，避免三段说明长短不一时切换分段导致编辑区跳动
            Text(ruleList.hint)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(height: 32, alignment: .top)

            TextEditor(text: ruleBinding)
                .font(.system(size: 11.5, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                )
                .frame(maxHeight: .infinity)
        }
    }

    private var ruleBinding: Binding<String> {
        switch ruleList {
        case .whitelist: return $model.whitelistText
        case .allow:     return $model.allowPhrasesText
        case .danger:    return $model.dangerPhrasesText
        }
    }

    // MARK: - 清洁键盘

    private var cleaningPage: some View {
        Group {
            PageHeader(
                title: "清洁键盘",
                subtitle: "临时屏蔽键盘输入，方便擦拭。"
            )

            if !hasAccessibility {
                NoticeBanner(
                    text: "缺少辅助功能权限，无法接管键盘。",
                    actionTitle: "去授权",
                    action: PermissionManager.openAccessibilitySettings
                )
            }

            SettingsCard("退出条件") {
                SliderRow(
                    title: "连按 Esc 退出",
                    value: $model.escapeCount,
                    range: 2...10,
                    step: 1,
                    readout: "\(Int(model.escapeCount)) 次"
                )
                SliderRow(
                    title: "超时自动退出",
                    value: $model.autoExitMinutes,
                    range: 0...60,
                    step: 1,
                    readout: model.autoExitMinutes == 0 ? "关闭" : "\(Int(model.autoExitMinutes)) 分钟"
                )
            }

            SettingsCard("屏蔽范围") {
                ToggleRow(title: "同时屏蔽触控板与鼠标", isOn: $model.blockTrackpad)
                if model.blockTrackpad {
                    CardDivider()
                    Footnote(
                        "遮罩上的按钮也会点不动，只能靠连按 Esc、⌥⌘K、等超时退出，或用 ⌘⌥Esc 强制退出 Yesir。",
                        tint: .orange,
                        symbol: "exclamationmark.triangle.fill"
                    )
                }
            }

            SettingsCard("退出方式") {
                BulletList(items: [
                    "点击遮罩上的「结束清洁模式」按钮",
                    "连按 Esc，次数见上",
                    "再按一次 ⌥⌘K",
                    "⌘⌥Esc 打开系统强制退出窗口"
                ])
                Footnote("退出 Yesir 或重启电脑也会立刻恢复键盘。")
            }

            SettingsCard("拦不住的按键") {
                Footnote("电源键 / Touch ID、Caps Lock 指示灯、部分机型的固件级亮度键")
            }
        }
    }

    // MARK: - 关于

    private var aboutPage: some View {
        Group {
            // 这一页的主角是图标和版本号，不需要再顶一个「关于」标题重复侧边栏
            AppIdentity()

            SettingsCard("软件更新") {
                UpdateRow(service: updates)
            }

            SettingsCard("我们的其他产品") {
                ProductPromoRow(
                    name: "Flix",
                    tagline: "像聊天一样传文件",
                    site: "flix.center",
                    url: "https://flix.center",
                    logo: "FlixLogo"
                )
            }
        }
        .onAppear {
            // 人已经看到这一页了，红点的任务就完成了
            updates.markFoundReleaseSeen()
            // 顺手查一次，但隔得太近就不打扰 GitHub
            updates.checkIfStale()
        }
    }
}

// MARK: - 分类

private enum SettingsTab: String, CaseIterable, Identifiable {
    case autoAllow
    case rules
    case cleaning
    case about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .autoAllow: return "自动同意"
        case .rules:     return "匹配规则"
        case .cleaning:  return "清洁键盘"
        case .about:     return "关于"
        }
    }

    var symbol: String {
        switch self {
        case .autoAllow: return "checkmark.shield"
        case .rules:     return "list.bullet.rectangle"
        case .cleaning:  return "keyboard"
        case .about:     return "info.circle"
        }
    }

    /// 侧边栏里露出的项。「匹配规则」只服务于「自动同意」，
    /// 只能从那一页下钻进入，不在侧边栏占位。
    /// 「保持亮屏」一个可调项都没有，不占设置页，只在快捷面板上开关。
    /// 「关于」不是功能，排在最后。
    static let sidebarItems: [SettingsTab] = [.autoAllow, .cleaning, .about]

    /// 当前页在侧边栏里归属哪一项。子页沿用父项的高亮。
    var sidebarOwner: SettingsTab { self == .rules ? .autoAllow : self }

    /// 「关于」没有可调项，纯展示页，底栏不必提示保存时机。
    var hasEditableSettings: Bool {
        switch self {
        case .about: return false
        default:     return true
        }
    }
}

private enum RuleList: String, CaseIterable, Identifiable {
    case whitelist
    case allow
    case danger

    var id: String { rawValue }

    var title: String {
        switch self {
        case .whitelist: return "应用白名单"
        case .allow:     return "确认按钮文案"
        case .danger:    return "危险词"
        }
    }

    var hint: String {
        switch self {
        case .whitelist:
            return "每行一个 bundle id，按前缀匹配。例如填 com.jetbrains 就覆盖全系 JetBrains IDE。"
        case .allow:
            return "按钮标题需与其中一条完全一致才会被点击，允许「Allow (⌘⏎)」这类附加后缀。"
        case .danger:
            return "只要按钮标题或弹窗正文里出现任意一条，整个弹窗就跳过。优先级高于上面两份名单。"
        }
    }
}

// MARK: - 组件

/// 通往子页的入口，整块可点，右侧带 chevron。
private struct DrillDownCard: View {
    let symbol: String
    let title: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 14))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 20)
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(Color.primary.opacity(hovering ? 0.05 : 0))
        )
        .cardSurface()
        .onHover { hovering = $0 }
    }
}

/// 「关于」页的主角：图标 + 名称 + 版本号，整块居中，顺带充当这一页的页头。
private struct AppIdentity: View {
    var body: some View {
        VStack(spacing: 10) {
            AppIconImage(size: 72)
            VStack(spacing: 3) {
                Text(Bundle.main.appDisplayName)
                    .font(.system(size: 17, weight: .semibold))
                Text(Bundle.main.appVersionDescription)
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.vertical, 22)
        .cardSurface()
    }
}

/// 应用自己的图标。开发时直跑二进制拿不到 .icns，退到占位图形而不是留一块空白。
private struct AppIconImage: View {
    let size: CGFloat

    var body: some View {
        if let icon = Bundle.main.appIconImage {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
                .accessibilityLabel("\(Bundle.main.appDisplayName) 应用图标")
        } else {
            Image(systemName: "app.dashed")
                .font(.system(size: size * 0.55, weight: .light))
                .foregroundStyle(.secondary)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}

/// 「关于」页的更新入口：左边一句状态，右边一个按钮。
///
/// 发现新版本不弹窗，就在这里摆着，外面靠红点把人引进来。更新说明直接显示
/// GitHub Release 的正文，不另维护一份文案。
private struct UpdateRow: View {

    @ObservedObject var service: UpdateService

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(service.statusTitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.primary)
                    if let detail = service.statusDetail {
                        Text(detail)
                            .font(.system(size: 11))
                            .foregroundStyle(isFailed ? Color.orange : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                action
            }

            if let notes = releaseNotes {
                CardDivider()
                VStack(alignment: .leading, spacing: 5) {
                    Text("更新说明")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    // 发布说明可能很长。不嵌一层滚动区（嵌了之后鼠标停在里面，
                    // 外面那层整页滚动就不听使唤了），长了就截断，剩下的去 GitHub 看。
                    Text(notes)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(10)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("在 GitHub 上看完整说明") { service.openReleasesPage() }
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                }
            }
        }
    }

    @ViewBuilder
    private var action: some View {
        switch service.phase {
        case .checking, .downloading, .verifying, .installing:
            ProgressView()
                .controlSize(.small)
        case .found:
            Button("立即更新") { service.installFoundRelease() }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
        case .failed:
            Button("重试") { service.checkNow() }
                .controlSize(.small)
        case .idle, .upToDate:
            Button("检查更新") { service.checkNow() }
                .controlSize(.small)
        }
    }

    private var isFailed: Bool {
        if case .failed = service.phase { return true }
        return false
    }

    private var releaseNotes: String? {
        guard let release = service.foundRelease, !release.notes.isEmpty else { return nil }
        return release.notes
    }
}

/// 「有东西要你看一眼」的小红点。只表示有未读，不带数字。
struct BadgeDot: View {
    var diameter: CGFloat = 7

    var body: some View {
        Circle()
            .fill(Color.red)
            .frame(width: diameter, height: diameter)
            .overlay(
                Circle().stroke(Color.white.opacity(0.65), lineWidth: 0.5)
            )
            .accessibilityLabel("有新版本")
    }
}

/// 其他产品的推广位。整行可点，跳浏览器打开官网。
private struct ProductPromoRow: View {
    let name: String
    let tagline: String
    let site: String
    let url: String
    let logo: String

    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 11) {
                logoTile

                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(tagline)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                HStack(spacing: 3) {
                    Text(site)
                        .font(.system(size: 11))
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 9, weight: .bold))
                }
                .foregroundStyle(hovering ? Color.accentColor : Color.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("在浏览器中打开 \(site)")
        .accessibilityLabel("\(name)：\(tagline)，打开官网 \(site)")
    }

    /// 白底圆角磁贴。产品 logo 是透明背景的深色图形，直接放在卡片上，
    /// 深色模式里深色部分会糊在背景里看不见，所以垫一层固定白底。
    private var logoTile: some View {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(Color.white)
            .frame(width: 38, height: 38)
            .overlay {
                if let image = Bundle.main.image(forResource: logo) {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .padding(7)
                } else {
                    // 开发时直跑二进制拿不到资源，退到符号占位
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(Color.primary.opacity(0.1), lineWidth: 1)
            )
            .accessibilityHidden(true)
    }

    private func open() {
        guard let target = URL(string: url) else { return }
        NSWorkspace.shared.open(target)
    }
}

/// 每页顶部的标题与一句话说明。
private struct PageHeader: View {
    let title: String
    let subtitle: String?
    let backTitle: String?
    let onBack: (() -> Void)?

    init(
        title: String,
        subtitle: String? = nil,
        backTitle: String? = nil,
        onBack: (() -> Void)? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.backTitle = backTitle
        self.onBack = onBack
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            // 子页在侧边栏里没有入口，返回上一层要靠这个链接
            if let backTitle, let onBack {
                BackLink(title: backTitle, action: onBack)
            }
            Text(title)
                .font(.system(size: 15, weight: .semibold))
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 2)
    }
}

private struct BackLink: View {
    let title: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 9, weight: .bold))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(hovering ? Color.accentColor : Color.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct SidebarRow: View {
    let title: String
    let symbol: String
    let isSelected: Bool
    var showsBadge = false
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12))
                    .frame(width: 17)
                Text(title)
                    .font(.system(size: 12.5))
                Spacer(minLength: 0)
                if showsBadge {
                    BadgeDot()
                }
            }
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(background)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    private var background: Color {
        if isSelected { return .accentColor }
        return hovering ? Color.primary.opacity(0.07) : .clear
    }
}

/// 一组相关设置。标题可省略（只有一项设置时不需要分组名）。
private struct SettingsCard<Content: View>: View {
    let title: String?
    @ViewBuilder let content: () -> Content

    init(_ title: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let title {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .cardSurface()
    }
}

/// 标题（+ 说明）在左、开关在右。
private struct ToggleRow: View {
    let title: String
    let subtitle: String?
    @Binding var isOn: Bool

    init(title: String, subtitle: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.subtitle = subtitle
        _isOn = isOn
    }

    var body: some View {
        // 只有标题时左右垂直居中；带说明时改成顶对齐，让开关对着标题那一行，
        // 而不是被两行文字的中线推下去。
        HStack(alignment: subtitle == nil ? .center : .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5))
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

/// 定宽标签 + 滑块 + 定宽读数，保证同一卡片里多行滑块的起止位置对齐。
private struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let readout: String

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 12.5))
                .frame(width: 84, alignment: .leading)
            // step 不交给 Slider：macOS 上带 step 的 Slider 会把每一级都画成刻度点，
            // 「每分钟上限」这种上百级的滑块会糊成一条虚线。改成在绑定里就近取整。
            Slider(value: snapped, in: range)
            Text(readout)
                .font(.system(size: 11.5))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 54, alignment: .trailing)
        }
    }

    private var snapped: Binding<Double> {
        Binding(
            get: { value },
            set: { raw in
                let steps = ((raw - range.lowerBound) / step).rounded()
                let stepped = range.lowerBound + steps * step
                value = min(max(stepped, range.lowerBound), range.upperBound)
            }
        )
    }
}

/// 单选项，比原生 radioGroup 多一行说明。
private struct RadioRow: View {
    let title: String
    let subtitle: String?
    let isSelected: Bool
    let action: () -> Void

    init(title: String, subtitle: String? = nil, isSelected: Bool, action: @escaping () -> Void) {
        self.title = title
        self.subtitle = subtitle
        self.isSelected = isSelected
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            // 和 ToggleRow 一致：只有标题时圆点与标题垂直居中，带说明时顶对齐
            HStack(alignment: subtitle == nil ? .center : .top, spacing: 8) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 13))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.primary)
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 卡片内的补充说明。橙色 + 图标时用作警告。
private struct Footnote: View {
    let text: String
    let tint: Color
    let symbol: String?

    init(_ text: String, tint: Color = .secondary, symbol: String? = nil) {
        self.text = text
        self.tint = tint
        self.symbol = symbol
    }

    var body: some View {
        HStack(alignment: .top, spacing: 5) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 10))
                    .foregroundStyle(tint)
                    .padding(.top, 1.5)
            }
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(tint)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

private struct BulletList: View {
    let items: [String]
    let symbol: String

    init(items: [String], symbol: String = "checkmark") {
        self.items = items
        self.symbol = symbol
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(items, id: \.self) { item in
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: symbol)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 11)
                        .padding(.top, 2.5)
                    Text(item)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
        }
    }
}

/// 权限缺失这类需要用户动手的提示，带跳转按钮。
private struct NoticeBanner: View {
    let text: String
    let actionTitle: String?
    let action: (() -> Void)?

    init(text: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.text = text
        self.actionTitle = actionTitle
        self.action = action
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.orange)
            Text(text)
                .font(.system(size: 11.5))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.orange.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.orange.opacity(0.28), lineWidth: 1)
        )
    }
}

/// 卡片内部的分隔线，用来区分同一卡片里的不同类型控件。
private struct CardDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.07))
            .frame(height: 1)
            .padding(.vertical, 1)
    }
}

// MARK: - 应用信息

private extension Bundle {

    var appDisplayName: String {
        (infoDictionary?["CFBundleDisplayName"] as? String)
            ?? (infoDictionary?["CFBundleName"] as? String)
            ?? "Yesir"
    }

    /// 「版本 1.0.0（构建 3）」。构建号缺失或与版本号相同时就不重复展示。
    var appVersionDescription: String {
        let short = infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        guard let build = infoDictionary?["CFBundleVersion"] as? String,
              !build.isEmpty, build != short
        else {
            return "版本 \(short)"
        }
        return "版本 \(short)（构建 \(build)）"
    }

    /// 打好包的 .app 里有 AppIcon.icns；开发时直跑二进制没有，退回系统给的应用图标。
    var appIconImage: NSImage? {
        if let iconURL = url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: iconURL) {
            return image
        }
        return NSApp?.applicationIconImage
    }
}

private extension View {
    /// 卡片的圆角底色与描边。
    func cardSurface() -> some View {
        background(
            RoundedRectangle(cornerRadius: 9)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }
}
