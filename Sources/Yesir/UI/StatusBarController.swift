import AppKit
import Combine
import QuartzCore
import SwiftUI

/// 状态栏图标 + 快捷面板。
///
/// 左键弹出 `QuickPanelView`（图标 + 文字 + 开关的一列列表），
/// 右键给一个只有次要入口的精简菜单。
final class StatusBarController: NSObject, NSPopoverDelegate {

    private let statusItem: NSStatusItem
    private let panel = NSPopover()
    private let model = QuickPanelModel()
    private var settingsWindow: SettingsWindowController?
    private var observers: [NSObjectProtocol] = []

    /// 面板的 hosting controller，用来问 SwiftUI"内容理想多高"。
    private weak var panelHost: NSHostingController<QuickPanelView>?

    /// 面板内容任何变化都会走这里，用来重新对齐面板高度。
    private var modelChanges: AnyCancellable?

    /// 一条倒计时条的展开动画。
    private struct BarAnimation {
        var from: CGFloat
        var to: CGFloat
        var startedAt: CFTimeInterval
    }

    private var autoAllowBar: BarAnimation?
    private var keepAwakeBar: BarAnimation?
    private var logBar: BarAnimation?
    private var displayLink: CADisplayLink?

    /// 上一次看到的「最近动作」展开状态，用来发现它被切换了。
    private var lastShowsLog = false

    /// 两条倒计时条之外的内容高度，动画开始时记一次。
    private var barBaseHeight: CGFloat = 0

    /// 面板窗口的顶边。改尺寸期间要一直钉在这个位置上。
    ///
    /// NSPopover 自己按锚点重算 origin，取整方式和高度的奇偶有关 —— 实测高度在
    /// 289/290 之间变化时，顶边会在 954 和 955 之间来回跳，整个面板跟着上下抖 1pt。
    private var pinnedPanelTop: CGFloat?

    /// 倒计时条展开/收起的时长。
    ///
    /// 行程只有 31pt，又是整点步进（见 `snapToWholePoint`），时长太短的话中间
    /// 只剩几级可走。0.22 秒下大约 16 级，看着是连续滑动。
    private static let barDuration: CFTimeInterval = 0.22



    /// 面板最近一次关闭的时间。点状态栏图标时，transient popover 可能已经
    /// 被这一次点击自己关掉了，不加判断就会立刻又弹出来。
    private var lastCloseAt: Date?

    private let autoAllow = AutoAllowService.shared
    private let keepAwake = KeepAwakeService.shared
    private let cleaning = KeyboardCleaningService.shared

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        let hosting = NSHostingController(rootView: QuickPanelView(model: model))
        // 不用 .preferredContentSize 自动跟随：那条路径下 popover 的高度是一步跳到位的
        // （NSPopover 不过渡尺寸，animates 开或关都一样），倒计时条一展开整个面板就
        // "咯噔"一下。改成自己管：视图量出目标高度，下面 setPanelHeight 动画过去。
        hosting.sizingOptions = []
        panelHost = hosting
        panel.contentViewController = hosting
        panel.behavior = .transient
        panel.animates = false
        panel.delegate = self
        panel.contentSize = idealPanelSize()

        model.onOpenSettings = { [weak self] in
            self?.closePanel()
            self?.openSettings()
        }
        model.onQuit = { NSApp.terminate(nil) }
        model.onRequestClose = { [weak self] in self?.closePanel() }
        // 面板高度跟着内容走。
        //
        // 不走 SwiftUI 的 preference / GeometryReader 上报：实测那条路只在首次布局
        // 回调一次（而且值是 0），之后内容再变也不再回调，面板就永远不跟着动了。
        // 改成这边主动量：model 的每一次变更都在下一个 runloop 回合问一次
        // sizeThatFits —— 开关、倒计时条、「最近动作」、权限提醒全都覆盖到。
        modelChanges = model.objectWillChange
            .sink { [weak self] _ in
                // objectWillChange 是"将要变"，等下一回合新状态才落地
                DispatchQueue.main.async {
                    guard let self else { return }
                    if self.model.showsLog != self.lastShowsLog {
                        self.lastShowsLog = self.model.showsLog
                        self.syncLogSection()
                        return
                    }
                    // 展开动画期间由 stepBars 逐帧负责尺寸，这里别插手
                    guard self.displayLink == nil else { return }
                    self.syncPanelHeight()
                }
            }
        syncBars()

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked)
            _ = button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        updateIcon()

        for name in [AutoAllowService.didChangeState,
                     KeepAwakeService.didChangeState,
                     KeyboardCleaningService.didChangeState] {
            let token = NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                self?.updateIcon()
                self?.syncBars()
            }
            observers.append(token)
        }
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        displayLink?.invalidate()
    }

    // MARK: - 面板高度

    /// 问 SwiftUI 当前内容该占多大。`sizeThatFits` 不要求视图已经上窗口，
    /// 所以首次弹出之前就能把尺寸定好，不会"先弹出再抖一下"。
    ///
    /// 提议高度故意给 0：面板底部有个 Spacer 兜着（它负责把内容钉在顶部），
    /// 提议只要大于内容就会被原样吐回来；提议 0 时返回的才是内容的理想高度。
    private func idealPanelSize() -> NSSize {
        let width = QuickPanelView.width
        guard let host = panelHost else { return NSSize(width: width, height: 1) }
        let fitted = host.sizeThatFits(in: NSSize(width: width, height: 0))
        return NSSize(width: width, height: max(fitted.height.rounded(), 1))
    }

    /// 把面板高度动画到 `height`。
    ///
    /// 为什么要自己插值：NSPopover 不会过渡自己的尺寸（`animates` 开或关都一样，
    /// 窗口高度一步跳到位），而 SwiftUI 的布局动画在 AppKit 这边读不到中间值
    /// （`preferredContentSize` 和 `GeometryReader` 报的都是终点高度）。
    /// 所以两边各跑一段：SwiftUI 让内容展开，这里让窗口长高，同时长、同曲线。
    /// 内容高度变了（「最近动作」展开、权限提醒出现等），把面板对齐过去。
    /// 这条路径不做动画：只有倒计时条的展开/收起走 `syncBars` 的逐帧动画。
    private func syncPanelHeight() {
        let size = idealPanelSize()
        guard abs(size.height - panel.contentSize.height) > 0.5 else { return }
        applyPanelHeight(size.height)
    }

    /// 改面板高度，并把窗口顶边按住。
    ///
    /// 只设 `contentSize` 的话，popover 会自己重算窗口位置，顶边随高度的奇偶在
    /// 相邻两个整点之间跳 —— 面板整体上下抖。改完立刻把 origin 拨回去，
    /// 顶边就是恒定的；箭头画在窗口顶部，所以它也不会跟着偏。
    private func applyPanelHeight(_ height: CGFloat) {
        let target = max(height.rounded(), 1)
        guard abs(panel.contentSize.height - target) > 0.01 else { return }

        let window = panel.contentViewController?.view.window
        let top = pinnedPanelTop ?? window?.frame.maxY

        panel.contentSize = NSSize(width: QuickPanelView.width, height: target)

        guard let window = panel.contentViewController?.view.window, let top else { return }
        var frame = window.frame
        guard abs(frame.maxY - top) > 0.01 else { return }
        frame.origin.y = top - frame.height
        window.setFrame(frame, display: false)
    }

    // MARK: - 倒计时条的展开动画

    /// 把倒计时条动画到开关的当前状态。
    ///
    /// 展开比例由这里逐帧驱动，SwiftUI 那边不做动画 —— 因为窗口高度只能由 AppKit
    /// 动画，而 SwiftUI 的布局动画从 AppKit 读不到中间值。两边各跑一段动画的话，
    /// 时钟和曲线都不一样，每帧内容和窗口边缘都差一点，看着就是内容区在抖。
    /// 现在内容高度和窗口高度都由同一帧的同一个比例算出来，不可能对不齐。
    private func syncBars() {
        let autoAllowTarget: CGFloat = autoAllow.isActive ? 1 : 0
        let keepAwakeTarget: CGFloat = keepAwake.isActive ? 1 : 0

        // 面板没开着没有动画可言，直接到位，下次弹出就是对的
        guard panel.isShown else {
            autoAllowBar = nil
            keepAwakeBar = nil
            stopDisplayLink()
            model.bars.autoAllowFraction = autoAllowTarget
            model.bars.keepAwakeFraction = keepAwakeTarget
            panel.contentSize = idealPanelSize()
            return
        }

        let now = CACurrentMediaTime()
        if abs(model.bars.autoAllowFraction - autoAllowTarget) > 0.001 {
            autoAllowBar = BarAnimation(
                from: model.bars.autoAllowFraction, to: autoAllowTarget, startedAt: now
            )
        }
        if abs(model.bars.keepAwakeFraction - keepAwakeTarget) > 0.001 {
            keepAwakeBar = BarAnimation(
                from: model.bars.keepAwakeFraction, to: keepAwakeTarget, startedAt: now
            )
        }
        guard autoAllowBar != nil || keepAwakeBar != nil else { return }

        // 面板高度 = 两条倒计时条之外的内容高度 + 展开部分。前者在这一段动画里是
        // 常数，先记下来，动画期间每帧只做一次加法 —— 不能每帧去量尺寸。
        // 用量出来的理想高度当基准，而不是当前窗口高度：动画结束时也是按理想
        // 高度收口的，两头用同一个来源才不会在开头或结尾多出一个 1pt 的台阶。
        barBaseHeight = idealPanelSize().height - barsExtraHeight()
        // 整段动画把顶边钉在起始位置
        pinnedPanelTop = panel.contentViewController?.view.window?.frame.maxY
        startDisplayLink()
    }

    /// 把「最近动作」动画到展开/收起。
    ///
    /// 比倒计时条麻烦一点：这一段的高度取决于记录条数，不是常数。做法是动画开始前
    /// 先量出来钉住（`logHeight`），动画期间窗口和内容都按"它 × 比例"算，
    /// 动画结束再清零交回内容自己撑。
    private func syncLogSection() {
        let target: CGFloat = model.showsLog ? 1 : 0

        guard panel.isShown else {
            logBar = nil
            model.bars.logHeight = 0
            model.bars.logFraction = target
            panel.contentSize = idealPanelSize()
            return
        }

        let extra = QuickPanelView.logSectionHeight(entries: model.logEntries)
        guard extra > 1 else {
            model.bars.logFraction = target
            applyPanelHeight(idealPanelSize().height)
            return
        }

        // 基准高度从当前窗口高度倒推，而不是去量 —— 现在是静止状态，当前高度就是对的。
        let from = model.bars.logFraction
        let barExtras = QuickPanelView.autoOffBarHeight
            * (model.bars.autoAllowFraction + model.bars.keepAwakeFraction)
        barBaseHeight = panel.contentSize.height - barExtras - extra * from

        model.bars.logHeight = extra
        logBar = BarAnimation(from: from, to: target, startedAt: CACurrentMediaTime())
        pinnedPanelTop = panel.contentViewController?.view.window?.frame.maxY
        startDisplayLink()
    }

    /// 跟着屏幕刷新走。
    ///
    /// 不能用 `Timer`：间隔只能写死（1/60 秒），在 120Hz 的屏幕上就是隔帧更新，
    /// 看着就是帧率只有一半。display link 由显示这个视图的那块屏驱动，
    /// 屏幕多少赫兹就跑多少帧。
    private func startDisplayLink() {
        guard displayLink == nil, let view = panelHost?.view else { return }
        let link = view.displayLink(target: self, selector: #selector(stepBars))
        // 必须主动要高帧率：ProMotion 屏在画面静止时会把刷新率降到 20Hz 上下，
        // 不要的话这段 0.18 秒的动画只有六七帧，看着就是卡。
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func stepBars() {
        guard panel.isShown else {
            stopDisplayLink()
            return
        }

        let now = CACurrentMediaTime()
        var running = false

        if let bar = autoAllowBar {
            let (value, done) = Self.interpolate(bar, at: now)
            model.bars.autoAllowFraction = Self.snapToWholePoint(value)
            if done { autoAllowBar = nil } else { running = true }
        }
        if let bar = keepAwakeBar {
            let (value, done) = Self.interpolate(bar, at: now)
            model.bars.keepAwakeFraction = Self.snapToWholePoint(value)
            if done { keepAwakeBar = nil } else { running = true }
        }
        if let bar = logBar {
            let (value, done) = Self.interpolate(bar, at: now)
            // 按整点对齐，理由同 snapToWholePoint
            let height = max(model.bars.logHeight, 1)
            model.bars.logFraction = (value * height).rounded() / height
            if done { logBar = nil } else { running = true }
        }

        // 和上面那两个比例同一帧、同一个值算出来，所以窗口和内容永远一致
        applyPanelHeight(barBaseHeight + barsExtraHeight())
        if !running {
            // 交回内容自己撑开，之后新来的日志照样能把面板顶高
            model.bars.logHeight = 0
            // 动画走完再量一次，把累积的零点几像素抹平
            applyPanelHeight(idealPanelSize().height)
            pinnedPanelTop = nil
            stopDisplayLink()
        }
    }

    /// 把比例对齐到整点高度。
    ///
    /// 这一条总行程只有 31pt，中间值带小数的话，窗口高度和下面各行的位置会各自
    /// 按像素网格取整、每帧舍入方向还不一样，看着就是面板在抖。对齐之后行程仍有
    /// 31 级，对 0.18 秒的动画足够细。
    private static func snapToWholePoint(_ fraction: CGFloat) -> CGFloat {
        let height = QuickPanelView.autoOffBarHeight
        return (fraction * height).rounded() / height
    }

    /// 可折叠区块当前占掉的高度：两条倒计时条 + 「最近动作」。
    private func barsExtraHeight() -> CGFloat {
        QuickPanelView.autoOffBarHeight
            * (model.bars.autoAllowFraction + model.bars.keepAwakeFraction)
            + model.bars.logHeight * model.bars.logFraction
    }

    private static func interpolate(
        _ bar: BarAnimation, at now: CFTimeInterval
    ) -> (value: CGFloat, done: Bool) {
        let progress = min((now - bar.startedAt) / barDuration, 1)
        // ease-in-out 而不是 ease-out：总行程只有 31pt，ease-out 的头一帧就要走掉
        // 七八个点，读起来像"先弹一下再慢慢爬"。两头都放缓才像一次完整的滑动。
        let eased = progress < 0.5
            ? 4 * pow(progress, 3)
            : 1 - pow(-2 * progress + 2, 3) / 2
        return (bar.from + (bar.to - bar.from) * CGFloat(eased), progress >= 1)
    }

    // MARK: - 图标

    /// 状态栏图标固定占这么大。
    ///
    /// SF Symbol 的描边和实心变体原生尺寸并不一致（hand.thumbsup 是 18×19，
    /// hand.thumbsup.fill 是 17.5×18）。直接换图会改变状态栏按钮的 frame，
    /// 而 popover 就挂在这个按钮上，锚点跟着变，已经打开的面板会挪一下 ——
    /// 用户看到的就是「开个开关，菜单跳一下」。
    /// 两个变体都画进同一块画布，切换时按钮尺寸恒定，面板就不会动。
    private static let iconSize = NSSize(width: 18, height: 19)

    private var iconCache: [String: NSImage] = [:]

    private func icon(_ symbolName: String) -> NSImage? {
        if let cached = iconCache[symbolName] { return cached }

        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Yesir")?
            .withSymbolConfiguration(config) else { return nil }

        let size = Self.iconSize
        // 偏移不取整：让两个变体的视觉中心精确重合，切换时连图形本身都不会位移。
        // drawingHandler 版 NSImage 是矢量的，按需重绘，不会因为固定尺寸而失真。
        let canvas = NSImage(size: size, flipped: false) { _ in
            symbol.draw(
                at: NSPoint(
                    x: (size.width - symbol.size.width) / 2,
                    y: (size.height - symbol.size.height) / 2
                ),
                from: .zero,
                operation: .sourceOver,
                fraction: 1
            )
            return true
        }
        canvas.isTemplate = true
        iconCache[symbolName] = canvas
        return canvas
    }

    private func updateIcon() {
        guard let button = statusItem.button else { return }

        // 不按功能区分形状：状态栏只需要回答"Yesir 在不在干活"。
        // 任一功能生效就是实心大拇指，全部关闭才是描边。
        // 具体开了哪几项交给 toolTip 和面板去说明。
        let isWorking = cleaning.isActive
            || cleaning.isCountingDown
            || autoAllow.isActive
            || keepAwake.isActive
        let symbolName = isWorking ? "hand.thumbsup.fill" : "hand.thumbsup"

        button.image = icon(symbolName)

        var active: [String] = []
        if autoAllow.isActive { active.append("自动同意 AI 授权") }
        if keepAwake.isActive { active.append("保持亮屏") }
        if cleaning.isActive { active.append("清洁模式") }
        button.toolTip = active.isEmpty ? "Yesir · 全部关闭" : "Yesir · " + active.joined(separator: " / ")
    }

    // MARK: - 点击

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        let flags = event?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
        if event?.type == .rightMouseUp || flags.contains(.control) {
            showContextMenu()
        } else {
            togglePanel()
        }
    }

    private func togglePanel() {
        if panel.isShown {
            closePanel()
            return
        }
        // 刚刚才关（就是这次点击关的），不要马上重开
        if let lastCloseAt, Date().timeIntervalSince(lastCloseAt) < 0.25 {
            self.lastCloseAt = nil
            return
        }
        showPanel()
    }

    private func showPanel() {
        guard let button = statusItem.button else { return }
        model.panelDidOpen()
        // 关着的这段时间里内容可能变了（倒计时走完自动关、权限刚授上），
        // 弹出前把可折叠的区块和尺寸都对一次，避免弹出来再跳一下
        lastShowsLog = model.showsLog
        syncBars()
        syncLogSection()
        panel.contentSize = idealPanelSize()
        panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // 不切换应用激活状态，只让面板成为 key window，
        // 这样 hover / 开关的高亮表现正常。
        panel.contentViewController?.view.window?.makeKey()
    }

    private func closePanel() {
        guard panel.isShown else { return }
        panel.performClose(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        lastCloseAt = Date()
        stopDisplayLink()
        autoAllowBar = nil
        keepAwakeBar = nil
        logBar = nil
        model.bars.logHeight = 0
        pinnedPanelTop = nil
        model.panelDidClose()
    }

    // MARK: - 右键菜单

    /// 面板里放不下、也不该常驻的次要入口。
    private func showContextMenu() {
        closePanel()

        let menu = NSMenu()
        menu.addItem(menuItem("设置…", #selector(openSettings), key: ","))
        menu.addItem(.separator())
        menu.addItem(header("权限"))
        menu.addItem(menuItem(
            "辅助功能：\(PermissionManager.hasAccessibility ? "已授权" : "未授权")",
            #selector(openAccessibility)
        ))
        menu.addItem(menuItem(
            "屏幕录制：\(PermissionManager.hasScreenRecording ? "已授权" : "未授权")",
            #selector(openScreenRecording)
        ))
        menu.addItem(.separator())
        menu.addItem(menuItem("退出 Yesir", #selector(quit), key: "q"))

        // NSStatusItem 只有挂了 menu 才会自己弹，用完立刻摘掉，
        // 否则左键也会变成弹菜单。performClick 是模态的，返回时菜单已经关了。
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func menuItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func header(_ text: String) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.attributedTitle = NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
        return item
    }

    // MARK: - 动作

    @objc private func openAccessibility() {
        PermissionManager.openAccessibilitySettings()
    }

    @objc private func openScreenRecording() {
        // 同上：先请求一次，Yesir 才会出现在录屏权限列表里
        PermissionManager.requestScreenRecording()
        PermissionManager.openScreenRecordingSettings()
    }

    @objc private func openSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController()
        }
        settingsWindow?.show()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
