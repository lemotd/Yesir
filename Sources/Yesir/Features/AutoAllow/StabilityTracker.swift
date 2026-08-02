import Foundation

/// 候选稳定性跟踪。
///
/// 存在的原因：AX 树在两个时刻可能是不完整的——窗口刚创建、以及进程正在退出。
/// 这时能读到按钮但读不到弹窗正文，而危险词防护完全建立在正文上，
/// 于是一个「确认支付」的弹窗会因为读不到内容而被当成安全弹窗点掉。
///
/// 做法是要求同一个按钮连续两轮扫描都出现、且上下文文本完全一致，
/// 才认为界面已经稳定、可以基于它做安全判断。代价是延迟一个扫描周期。
final class StabilityTracker {

    /// 上下文长时间不稳定（带动画或倒计时的界面）时丢弃登记，避免无限积累。
    private let expiry: CFAbsoluteTime = 20

    private var seen: [String: (context: String, firstSeen: CFAbsoluteTime)] = [:]

    /// 候选是否已稳定。第一次见到只登记；上下文变了就重新计时。
    func isStable(_ candidate: AllowCandidate) -> Bool {
        let key = candidate.signature
        let now = CFAbsoluteTimeGetCurrent()

        guard let previous = seen[key] else {
            seen[key] = (candidate.contextText, now)
            return false
        }

        if previous.context == candidate.contextText {
            // 保留登记：只要上下文不变就一直算稳定。
            // 判定成功后清掉登记会让下一轮又退回"第一次见到"，
            // 造成稳定/不稳定来回跳。
            return true
        }

        seen[key] = (candidate.contextText, now)
        return false
    }

    func prune() {
        let now = CFAbsoluteTimeGetCurrent()
        seen = seen.filter { now - $0.value.firstSeen < expiry }
    }

    func reset() {
        seen.removeAll()
    }
}
