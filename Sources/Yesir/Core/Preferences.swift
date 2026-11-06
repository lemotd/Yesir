import Foundation

/// 全局配置。所有值持久化到 UserDefaults，修改后通过 `Preferences.didChange` 通知广播。
final class Preferences {

    static let shared = Preferences()

    static let didChange = Notification.Name("YesirPreferencesDidChange")

    private let defaults = UserDefaults.standard

    /// 已废弃的配置键。从旧版本升级上来时清掉，免得在 plist 里留一堆没人读的垃圾。
    private static let obsoleteKeys = [
        "keepAwake.aggressive",     // 强力模式已并入保持亮屏主开关，不再是独立选项
        "keepAwake.preventSystemSleep",  // 阻止系统待机改为恒定开启，不再是独立选项
        "keyboardCleaning.countdown",    // 进入前倒计时固定 3 秒，改为按 Esc 取消
        "autoAllow.engine.ax",      // 三个检测引擎改为恒定全开，不再是独立选项
        "autoAllow.engine.terminal",
        "autoAllow.engine.ocr"
    ]

    private init() {
        Self.obsoleteKeys.forEach { defaults.removeObject(forKey: $0) }

        defaults.register(defaults: [
            Key.autoAllowEnabled: false,
            Key.autoAllowScanInterval: 0.8,
            Key.autoAllowRestrictToWhitelist: true,
            Key.autoAllowMaxClicksPerMinute: 20,
            Key.autoAllowRequireFrontmost: false,
            Key.autoAllowPlaySound: true,
            Key.autoAllowAutoOffMinutes: 0,

            Key.keepAwakeEnabled: false,
            Key.keepAwakeAutoOffMinutes: 0,

            Key.keyboardCleaningBlockTrackpad: false,
            Key.keyboardCleaningEscapeCount: 3,
            Key.keyboardCleaningAutoExitMinutes: 5,

            Key.launchAtLogin: false
        ])
    }

    // MARK: - Keys

    private enum Key {
        static let autoAllowEnabled = "autoAllow.enabled"
        static let autoAllowScanInterval = "autoAllow.scanInterval"
        static let autoAllowRestrictToWhitelist = "autoAllow.restrictToWhitelist"
        static let autoAllowWhitelist = "autoAllow.whitelist"
        static let autoAllowAllowPhrases = "autoAllow.allowPhrases"
        static let autoAllowDangerPhrases = "autoAllow.dangerPhrases"
        static let autoAllowMaxClicksPerMinute = "autoAllow.maxClicksPerMinute"
        static let autoAllowRequireFrontmost = "autoAllow.requireFrontmost"
        static let autoAllowPlaySound = "autoAllow.playSound"
        static let autoAllowAutoOffMinutes = "autoAllow.autoOffMinutes"

        static let keepAwakeEnabled = "keepAwake.enabled"
        static let keepAwakeAutoOffMinutes = "keepAwake.autoOffMinutes"

        static let keyboardCleaningBlockTrackpad = "keyboardCleaning.blockTrackpad"
        static let keyboardCleaningEscapeCount = "keyboardCleaning.escapeCount"
        static let keyboardCleaningAutoExitMinutes = "keyboardCleaning.autoExitMinutes"

        static let launchAtLogin = "app.launchAtLogin"

        static let updateSeenVersion = "update.seenVersion"
        static let updateLastCheckAt = "update.lastCheckAt"
    }

    // MARK: - 自动同意 AI 授权

    var autoAllowEnabled: Bool {
        get { defaults.bool(forKey: Key.autoAllowEnabled) }
        set { set(newValue, Key.autoAllowEnabled) }
    }

    /// 扫描间隔（秒），限制在 0.3 ~ 5.0 之间。
    var autoAllowScanInterval: TimeInterval {
        get { min(max(defaults.double(forKey: Key.autoAllowScanInterval), 0.3), 5.0) }
        set { set(newValue, Key.autoAllowScanInterval) }
    }

    /// true = 只在白名单应用里生效；false = 除硬黑名单外所有应用。
    var autoAllowRestrictToWhitelist: Bool {
        get { defaults.bool(forKey: Key.autoAllowRestrictToWhitelist) }
        set { set(newValue, Key.autoAllowRestrictToWhitelist) }
    }

    var autoAllowWhitelist: [String] {
        get { defaults.stringArray(forKey: Key.autoAllowWhitelist) ?? MatchRules.defaultWhitelist }
        set { set(newValue, Key.autoAllowWhitelist) }
    }

    var autoAllowPhrases: [String] {
        get { defaults.stringArray(forKey: Key.autoAllowAllowPhrases) ?? MatchRules.defaultAllowPhrases }
        set { set(newValue, Key.autoAllowAllowPhrases) }
    }

    var autoAllowDangerPhrases: [String] {
        get { defaults.stringArray(forKey: Key.autoAllowDangerPhrases) ?? MatchRules.defaultDangerPhrases }
        set { set(newValue, Key.autoAllowDangerPhrases) }
    }

    /// 每分钟最多自动确认次数，防止逻辑失控时疯狂点击。
    var autoAllowMaxClicksPerMinute: Int {
        get { min(max(defaults.integer(forKey: Key.autoAllowMaxClicksPerMinute), 1), 120) }
        set { set(newValue, Key.autoAllowMaxClicksPerMinute) }
    }

    /// 是否只处理当前前台应用的弹窗。
    var autoAllowRequireFrontmost: Bool {
        get { defaults.bool(forKey: Key.autoAllowRequireFrontmost) }
        set { set(newValue, Key.autoAllowRequireFrontmost) }
    }

    var autoAllowPlaySound: Bool {
        get { defaults.bool(forKey: Key.autoAllowPlaySound) }
        set { set(newValue, Key.autoAllowPlaySound) }
    }

    /// 开启后多少分钟自动关闭，0 表示不自动关闭。取值收敛到 `AutoOffTimer.options`。
    var autoAllowAutoOffMinutes: Int {
        get { AutoOffTimer.normalized(defaults.integer(forKey: Key.autoAllowAutoOffMinutes)) }
        set { set(AutoOffTimer.normalized(newValue), Key.autoAllowAutoOffMinutes) }
    }

    // MARK: - 保持亮屏

    var keepAwakeEnabled: Bool {
        get { defaults.bool(forKey: Key.keepAwakeEnabled) }
        set { set(newValue, Key.keepAwakeEnabled) }
    }

    /// 开启后多少分钟自动关闭，0 表示不自动关闭。取值收敛到 `AutoOffTimer.options`。
    var keepAwakeAutoOffMinutes: Int {
        get { AutoOffTimer.normalized(defaults.integer(forKey: Key.keepAwakeAutoOffMinutes)) }
        set { set(AutoOffTimer.normalized(newValue), Key.keepAwakeAutoOffMinutes) }
    }

    // MARK: - 清洁键盘

    var keyboardCleaningBlockTrackpad: Bool {
        get { defaults.bool(forKey: Key.keyboardCleaningBlockTrackpad) }
        set { set(newValue, Key.keyboardCleaningBlockTrackpad) }
    }

    /// 连按多少次 Esc 退出清洁模式。
    var keyboardCleaningEscapeCount: Int {
        get { min(max(defaults.integer(forKey: Key.keyboardCleaningEscapeCount), 2), 10) }
        set { set(newValue, Key.keyboardCleaningEscapeCount) }
    }

    /// 自动退出清洁模式的分钟数，0 表示不自动退出。
    var keyboardCleaningAutoExitMinutes: Int {
        get { min(max(defaults.integer(forKey: Key.keyboardCleaningAutoExitMinutes), 0), 60) }
        set { set(newValue, Key.keyboardCleaningAutoExitMinutes) }
    }

    // MARK: - 应用

    var launchAtLogin: Bool {
        get { defaults.bool(forKey: Key.launchAtLogin) }
        set { set(newValue, Key.launchAtLogin) }
    }

    // MARK: - 软件更新

    /// 用户已经在「关于」页看见过的新版本号。看过红点就灭掉，等下一个版本再亮。
    var updateSeenVersion: String? {
        get { defaults.string(forKey: Key.updateSeenVersion) }
        set { set(newValue ?? "", Key.updateSeenVersion) }
    }

    /// 上次检查更新的时间。只用来决定「这次该不该真的发请求」，不上报任何地方。
    var updateLastCheckAt: Date? {
        get { defaults.object(forKey: Key.updateLastCheckAt) as? Date }
        set { set(newValue ?? Date.distantPast, Key.updateLastCheckAt) }
    }

    // MARK: - Helper

    private func set(_ value: Any, _ key: String) {
        defaults.set(value, forKey: key)
        NotificationCenter.default.post(name: Preferences.didChange, object: nil)
    }

    func resetAutoAllowRules() {
        defaults.removeObject(forKey: Key.autoAllowAllowPhrases)
        defaults.removeObject(forKey: Key.autoAllowDangerPhrases)
        defaults.removeObject(forKey: Key.autoAllowWhitelist)
        NotificationCenter.default.post(name: Preferences.didChange, object: nil)
    }
}
