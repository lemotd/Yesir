import Foundation

/// 自动确认的匹配规则与安全边界。
///
/// 设计原则：宁可漏点，不可误点。任何一条命中危险规则，整个弹窗都直接放弃。
enum MatchRules {

    // MARK: - 可点击的按钮文案

    static let defaultAllowPhrases: [String] = [
        // 英文
        "allow", "allow once", "allow always", "always allow", "allow access",
        "approve", "accept", "yes", "continue", "proceed", "ok", "okay",
        "trust", "grant", "authorize", "run", "apply", "keep", "enable",
        "yes, and don't ask again", "yes, allow always", "don't ask again",
        // 中文
        "允许", "总是允许", "始终允许", "允许一次", "同意", "接受", "是",
        "继续", "确定", "好", "信任", "授权", "运行", "应用", "启用", "不再询问"
    ]

    /// 通用词：本身语义太泛，界面里随处可见（"Apply to"、"Continue reading"、"Run All Tests"）。
    ///
    /// 这些词只有整体等值才算确认按钮，不允许像 "Allow (⌘⏎)" 那样做前缀扩展。
    /// 实测教训：`apply` 走前缀匹配时命中了 Kiro 审批弹窗里的 "Apply to" 下拉框标签，
    /// 于是每轮都去点一个点不动的标签，把每分钟的动作配额白白耗光，
    /// 真正该点的 "Always allow" 反而一直排不上。
    ///
    /// 判定基于词本身而不是配置列表，所以老用户 plist 里存着的旧词表同样受这条约束。
    private static let genericPhrases: Set<String> = [
        "yes", "ok", "okay", "accept", "continue", "proceed", "run", "apply",
        "keep", "enable", "grant", "trust",
        "是", "好", "确定", "接受", "继续", "运行", "应用", "启用", "信任"
    ]

    // MARK: - 否决类按钮文案

    /// 中文和较长的英文词，直接看子串不会误伤。
    private static let declineSubstringMarkers: [String] = [
        "cancel", "reject", "always deny", "not now", "don't allow", "do not allow",
        "dont allow", "decline", "dismiss", "discard", "keep waiting",
        "取消", "拒绝", "不允许", "不同意", "稍后", "忽略", "跳过", "算了"
    ]

    /// 短英文词必须是独立单词，否则 "no" 会被 "not"、"now"、"none" 命中。
    private static let declineWordMarkers: Set<String> = [
        "no", "deny", "later", "skip", "abort", "stop", "never", "否"
    ]

    // MARK: - 危险文案：命中则整个弹窗跳过

    /// 出现在按钮标题或弹窗正文中即放弃处理。覆盖不可逆操作、权限授予、金钱相关。
    static let defaultDangerPhrases: [String] = [
        // 不可逆 / 破坏性
        "delete", "remove", "erase", "destroy", "wipe", "format", "reset",
        "uninstall", "revoke", "drop", "truncate", "overwrite", "discard",
        "force push", "force-push", "reset --hard", "rm -rf", "shutdown",
        "restart", "log out", "sign out", "revert",
        // 权限 / 安全
        "password", "passcode", "keychain", "full disk access", "accessibility access",
        "screen recording", "administrator", "admin privileges", "privileged",
        "sudo", "root access", "grant access to", "your data", "private key",
        "credentials", "token", "ssh key", "certificate", "disable protection",
        "disable gatekeeper", "csrutil", "system integrity",
        // 金钱 / 对外发布
        "pay", "payment", "purchase", "buy", "subscribe", "billing", "charge",
        "invoice", "checkout", "transfer", "withdraw",
        "publish", "deploy", "release", "merge", "send email", "send message",
        "post to", "share with", "make public",
        // 中文
        "删除", "移除", "抹掉", "清空", "格式化", "重置", "卸载", "撤销",
        "覆盖", "丢弃", "强制推送", "关机", "重启", "退出登录",
        "密码", "钥匙串", "完全磁盘访问", "辅助功能", "屏幕录制", "管理员",
        "私钥", "凭据", "证书", "系统完整性",
        "支付", "付款", "购买", "订阅", "账单", "扣款", "转账", "提现",
        "发布", "部署", "上线", "合并", "发送邮件", "公开"
    ]

    // MARK: - 默认白名单（bundle identifier 前缀匹配）

    static let defaultWhitelist: [String] = [
        // 编辑器 / IDE
        "com.todesktop.230313mzl4w4u92",      // Cursor
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.visualstudio.code.oss",
        "com.exafunction.windsurf",
        "dev.zed.Zed",
        "dev.kiro.desktop",
        "com.google.android.studio",
        "com.jetbrains",                       // 前缀覆盖全系 JetBrains
        // AI 客户端
        "com.anthropic.claudefordesktop",
        "com.openai.chat",
        "com.github.GitHubCopilot",
        // 终端
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "co.zeit.hyper",
        "com.raphaelamorim.rio",
        "org.alacritty",
        "com.tabby"
    ]

    // MARK: - 硬黑名单：永不介入（不可通过设置解除）

    /// 系统安全与授权相关进程。自动点击这些窗口等于把机器交出去。
    static let hardBlockedBundleIDs: Set<String> = [
        "com.apple.SecurityAgent",
        "com.apple.security.agent",
        "com.apple.SecurityAgentPlugin",
        "com.apple.systempreferences",
        "com.apple.systemsettings",
        "com.apple.Settings",
        "com.apple.UserNotificationCenter",
        "com.apple.coreservices.uiagent",
        "com.apple.CoreServicesUIAgent",
        "com.apple.installer",
        "com.apple.InstallAssistant",
        "com.apple.SoftwareUpdate",
        "com.apple.MobileSoftwareUpdate.UpdateBrainService",
        "com.apple.finder",
        "com.apple.keychainaccess",
        "com.apple.DiskUtility",
        "com.apple.Terminal.SecurityAgent",
        "com.apple.TCC",
        "com.apple.tccd",
        "com.apple.loginwindow",
        "com.apple.ScreenSaver.Engine",
        "com.apple.controlcenter",
        "com.apple.AppStore",
        "com.apple.storeuid",
        "com.apple.commerce"
    ]

    /// 硬黑名单的进程名兜底（有些安全进程拿不到 bundle id）。
    static let hardBlockedProcessNames: Set<String> = [
        "securityagent", "SecurityAgent", "authd", "tccd", "coreauthd",
        "loginwindow", "UserNotificationCenter", "CoreServicesUIAgent",
        "osascript", "AuthorizationHost"
    ]

    // MARK: - 判定

    static func isHardBlocked(bundleID: String?, processName: String?) -> Bool {
        if let bundleID {
            if hardBlockedBundleIDs.contains(bundleID) { return true }
            // 拦下所有 com.apple.* 里带 security / install / update / auth 字样的辅助进程
            let lower = bundleID.lowercased()
            if lower.hasPrefix("com.apple.") {
                for marker in ["security", "install", "softwareupdate", "auth", "tcc", "keychain", "store", "commerce"] {
                    if lower.contains(marker) { return true }
                }
            }
        }
        if let processName, hardBlockedProcessNames.contains(processName) { return true }
        return false
    }

    static func isWhitelisted(bundleID: String?, whitelist: [String]) -> Bool {
        guard let bundleID else { return false }
        let lower = bundleID.lowercased()
        return whitelist.contains { !$0.isEmpty && lower.hasPrefix($0.lowercased()) }
    }

    /// 归一化：小写、去除首尾空白、去掉末尾省略号与助记符下划线。
    static func normalize(_ text: String) -> String {
        var s = text.lowercased()
        s = s.replacingOccurrences(of: "…", with: "")
        s = s.replacingOccurrences(of: "...", with: "")
        s = s.replacingOccurrences(of: "\u{200E}", with: "")
        s = s.replacingOccurrences(of: "\u{200F}", with: "")
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        // 去掉常见的序号前缀，例如 "1. Yes" -> "yes"
        if let range = s.range(of: #"^[❯>\*\-\s]*\d+[\.\)、]\s*"#, options: .regularExpression) {
            s.removeSubrange(range)
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n.,:;!?\"'()[]{}"))
        return s
    }

    /// 按钮标题是否是一个"确认"按钮。要求整体等值或极接近，避免子串误伤。
    static func isAllowTitle(_ title: String, phrases: [String]) -> Bool {
        let n = normalize(title)
        guard !n.isEmpty, n.count <= 40 else { return false }
        for phrase in phrases {
            let p = normalize(phrase)
            guard !p.isEmpty else { continue }
            if n == p { return true }
            // 泛词只认整体等值：放开前缀会把 "Apply to"、"Continue reading" 之类的
            // 界面标签当成确认按钮
            guard !genericPhrases.contains(p) else { continue }
            // 语义明确的词允许带后缀，覆盖 "Allow (⌘⏎)" / "Yes, proceed" 这类写法
            if n.hasPrefix(p + " ") || n.hasPrefix(p + ",") || n.hasPrefix(p + "、") { return true }
        }
        return false
    }

    /// 文本里是否存在"否决"选项。
    ///
    /// 用来确认这确实是一个在等人抉择的弹窗：真正的授权弹窗一定给得起一条退路
    /// （Cancel / Reject / Always deny），而工具栏上那排 Run、Apply、Continue 不会。
    /// 这是 GUI 场景下区分"弹窗按钮"和"普通界面按钮"最省事也最可靠的特征。
    static func containsDeclineOption(_ text: String) -> Bool {
        let lower = text.lowercased()
        for marker in declineSubstringMarkers where lower.contains(marker) { return true }
        let tokens = Set(
            lower.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        )
        return !declineWordMarkers.isDisjoint(with: tokens)
    }

    /// 这个按钮是不是"永久授权"——一次点击换掉之后所有的询问机会。
    ///
    /// 不是不能点，但同一个弹窗里若还有只授权一次的选项，那个显然更该点。
    static func isPersistentGrant(_ title: String) -> Bool {
        let n = normalize(title)
        for marker in ["always", "don't ask", "dont ask", "all future", "every time",
                       "this session", "allow all",
                       "总是", "始终", "全部", "不再询问", "以后不再"] {
            if n.contains(marker) { return true }
        }
        return false
    }

    /// 文本中是否包含危险词。
    static func containsDanger(_ text: String, phrases: [String]) -> Bool {
        matchedDanger(text, phrases: phrases) != nil
    }

    /// 命中的第一个危险词，没有则返回 nil。
    ///
    /// 单独留一个返回具体词的版本，是为了让日志能写清 "因为哪个词跳过的"。
    /// 只说 "命中危险词" 的话，用户既不知道该改哪条规则，也没法判断这次拦得对不对。
    static func matchedDanger(_ text: String, phrases: [String]) -> String? {
        let lower = text.lowercased()
        for phrase in phrases {
            let p = phrase.lowercased().trimmingCharacters(in: .whitespaces)
            guard !p.isEmpty else { continue }
            if lower.contains(p) { return p }
        }
        return nil
    }
}
