import Foundation

/// 一次扫描使用的规则快照。从 Preferences 取一次，避免扫描过程中反复读 UserDefaults。
struct RuleSet {
    let allowPhrases: [String]
    let dangerPhrases: [String]
    let whitelist: [String]
    let restrictToWhitelist: Bool
    let requireFrontmost: Bool

    static func current() -> RuleSet {
        let prefs = Preferences.shared
        return RuleSet(
            allowPhrases: prefs.autoAllowPhrases,
            dangerPhrases: prefs.autoAllowDangerPhrases,
            whitelist: prefs.autoAllowWhitelist,
            restrictToWhitelist: prefs.autoAllowRestrictToWhitelist,
            requireFrontmost: prefs.autoAllowRequireFrontmost
        )
    }

    /// 候选是否通过安全检查。返回拒绝原因，nil 表示通过。
    func rejectionReason(for candidate: AllowCandidate) -> String? {
        if MatchRules.isHardBlocked(bundleID: candidate.bundleID, processName: candidate.appName) {
            return "系统安全窗口，永不自动确认"
        }
        if let word = MatchRules.matchedDanger(candidate.label, phrases: dangerPhrases) {
            return "按钮文案命中危险词「\(word)」"
        }
        if let word = MatchRules.matchedDanger(candidate.contextText, phrases: dangerPhrases) {
            return "弹窗内容命中危险词「\(word)」"
        }
        // 上下文太贫瘠说明没真正读到弹窗说明文字。危险词防护完全建立在这段文本上，
        // 读不到就等于没有防护——这种情况宁可不动手。
        let stripped = candidate.contextText
            .replacingOccurrences(of: candidate.label, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if stripped.count < 8 {
            return "读不到弹窗内容，无法判断是否安全"
        }
        // 界面按钮必须身处一个给得出退路的弹窗里。
        //
        // 这条闸门是随扫描范围放开一起加的：以前扫不到 Electron 应用的网页内容，
        // 现在一次能看到几百个按钮，IDE 工具栏上的 Run、Continue、OK 全都在里面。
        // 真正在等人抉择的弹窗一定同时摆着 Cancel / Reject / Always deny，
        // 工具栏按钮旁边不会有，用这个把两者分开。
        //
        // 终端引擎不走这条：它的判定本来就要求菜单里同时有 Yes 和 No。
        if candidate.source != .terminal, !MatchRules.containsDeclineOption(candidate.contextText) {
            return "旁边没有可拒绝的选项，不像在等确认的弹窗"
        }
        return nil
    }
}
