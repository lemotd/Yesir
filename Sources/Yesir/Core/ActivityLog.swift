import Foundation
import os

/// 内存里的滚动活动日志，供状态栏"最近动作"面板展示，同时写入 os_log 便于 Console.app 排查。
final class ActivityLog {

    static let shared = ActivityLog()

    static let didAppend = Notification.Name("YesirActivityLogDidAppend")

    struct Entry {
        let date: Date
        let level: Level
        let message: String

        var displayText: String {
            let f = DateFormatter()
            f.dateFormat = "HH:mm:ss"
            return "\(f.string(from: date))  \(level.symbol) \(message)"
        }
    }

    enum Level {
        case info, action, warn, error

        var symbol: String {
            switch self {
            case .info: return "·"
            case .action: return "✓"
            case .warn: return "!"
            case .error: return "✕"
            }
        }
    }

    private let logger = Logger(subsystem: "com.yesir.statusbar", category: "activity")
    private let queue = DispatchQueue(label: "com.yesir.activitylog")
    private var storage: [Entry] = []
    private let limit = 200

    private init() {}

    var entries: [Entry] {
        queue.sync { storage }
    }

    /// 最近 N 条，最新的在前。
    func recent(_ count: Int) -> [Entry] {
        queue.sync { Array(storage.suffix(count).reversed()) }
    }

    func log(_ message: String, level: Level = .info) {
        let entry = Entry(date: Date(), level: level, message: message)
        queue.sync {
            storage.append(entry)
            if storage.count > limit {
                storage.removeFirst(storage.count - limit)
            }
        }
        switch level {
        case .info, .action:
            // 用 default 级别而不是 info：info 只进内存 ring buffer，
            // 事后用 `log show` 查不到，排查问题时等于没有日志。
            logger.log("\(message, privacy: .public)")
        case .warn:
            logger.warning("\(message, privacy: .public)")
        case .error:
            logger.error("\(message, privacy: .public)")
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: ActivityLog.didAppend, object: entry)
        }
    }

    func clear() {
        queue.sync { storage.removeAll() }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: ActivityLog.didAppend, object: nil)
        }
    }
}
