// 诊断工具：直接调用生产代码的扫描 + 闸门链，逐个打印候选的判定结果。
// 与 Yesir 里跑的是同一份 AXButtonEngine / MatchRules / RuleSet，不是复刻。
//
// 编译（把生产源文件一起编进来）：
//   swiftc -O Tools/gate-probe.swift \
//     Sources/Yesir/Core/{MatchRules,Preferences,ActivityLog}.swift \
//     Sources/Yesir/Features/AutoAllow/{AXHelper,AXButtonEngine,AllowCandidate,RuleSet}.swift \
//     -o /tmp/gate-probe
// 用法：/tmp/gate-probe <bundleID前缀> [轮数]
import AppKit

@main
struct GateProbe {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard !args.isEmpty else { print("用法: gate-probe <bundleID前缀> [轮数]"); exit(1) }
        let prefix = args[0].lowercased()
        let rounds = args.count > 1 ? (Int(args[1]) ?? 5) : 5

        guard AXIsProcessTrusted() else { print("无辅助功能权限"); exit(2) }

        // 读用户真实的规则配置，验证老 plist 里的旧词表在新逻辑下的表现
        UserDefaults.standard.addSuite(named: "com.yesir.statusbar")

        guard let app = NSWorkspace.shared.runningApplications.first(where: {
            ($0.bundleIdentifier ?? "").lowercased().hasPrefix(prefix)
        }) else { print("找不到应用 \(prefix)"); exit(3) }

        let rules = RuleSet.current()
        print("目标 \(app.localizedName ?? "?") pid=\(app.processIdentifier)")
        print("规则来源：allow 词 \(rules.allowPhrases.count) 条，danger 词 \(rules.dangerPhrases.count) 条")
        print("（allowPhrases 含 apply = \(rules.allowPhrases.contains("apply"))）\n")

        for round in 1...rounds {
            let t0 = CFAbsoluteTimeGetCurrent()
            let candidates = AXButtonEngine.scan(app: app, rules: rules)
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000

            let s = AXButtonEngine.lastScanStats
            print("——— 第 \(round) 轮  耗时 \(String(format: "%.0f", ms))ms  窗口=\(s.windows) 节点=\(s.nodes) 按钮=\(s.buttons) 匹配=\(s.matched) 预算耗尽=\(s.budgetExhausted) ———")

            let ordered = candidates.sorted { a, b in
                if a.priority != b.priority { return a.priority < b.priority }
                return a.frame.origin.y > b.frame.origin.y
            }
            for c in ordered {
                let verdict = rules.rejectionReason(for: c) ?? "✅ 通过闸门，会被点"
                let ctx = c.contextText.replacingOccurrences(of: "\n", with: " ")
                print("  「\(c.label)」 priority=\(c.priority) 位置=(\(Int(c.frame.origin.x)),\(Int(c.frame.origin.y))) \(Int(c.frame.width))x\(Int(c.frame.height))")
                print("     判定：\(verdict)")
                print("     上下文(\(c.contextText.count)字)：\(ctx)")
            }
            if candidates.isEmpty { print("  （无匹配）") }
            print("")
            Thread.sleep(forTimeInterval: 1.2)
        }
    }
}
