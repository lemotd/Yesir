import Foundation
import ServiceManagement

/// 开机自启，基于 SMAppService（macOS 13+）。
///
/// 注意：ad-hoc 签名的 app 注册登录项可能被系统拒绝，这时会抛错并如实反馈给用户。
enum LoginItem {

    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static var status: SMAppService.Status {
        SMAppService.mainApp.status
    }

    static var statusDescription: String {
        switch SMAppService.mainApp.status {
        case .enabled: return "已开启"
        case .notRegistered: return "未开启"
        case .requiresApproval: return "待系统设置中批准"
        case .notFound: return "不可用（未以 .app 形式运行）"
        @unknown default: return "未知"
        }
    }

    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Result<Void, Error> {
        do {
            if enabled {
                if SMAppService.mainApp.status == .enabled {
                    return .success(())
                }
                try SMAppService.mainApp.register()
                ActivityLog.shared.log("已加入开机启动", level: .action)
            } else {
                try SMAppService.mainApp.unregister()
                ActivityLog.shared.log("已取消开机启动", level: .action)
            }
            Preferences.shared.launchAtLogin = enabled
            return .success(())
        } catch {
            ActivityLog.shared.log("设置开机启动失败：\(error.localizedDescription)", level: .error)
            return .failure(error)
        }
    }
}
