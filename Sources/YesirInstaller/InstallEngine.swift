import AppKit

/// 安装流程本体：把内嵌在自己 Resources 里的 Payload.zip 解开，装到 /Applications。
///
/// 为什么固定装到 /Applications：macOS 的 TCC 权限记录跟 App 的路径绑定，
/// 换个目录系统就当成另一个应用，用户已经授权过的「辅助功能」会失效。
///
/// 为什么载荷是 zip 而不是直接把 Yesir.app 放进 Resources：嵌套的 app bundle
/// 会打乱外层的代码签名结构，而 zip 只是普通资源文件；用 ditto 打包解包还能
/// 完整保留里面 Yesir.app 自己的签名。
final class InstallEngine {

    static let appName = "Yesir"
    static let bundleID = "com.yesir.statusbar"
    static let destinationPath = "/Applications/\(appName).app"

    static var destinationURL: URL {
        URL(fileURLWithPath: destinationPath)
    }

    enum Failure: LocalizedError {
        case payloadMissing
        case extractFailed(String)
        case installFailed(String)
        case authorizationCancelled
        case verifyFailed

        var errorDescription: String? {
            switch self {
            case .payloadMissing:
                return "安装包内容缺失，请重新下载安装器。"
            case .extractFailed(let detail):
                return "解包失败。\(detail)"
            case .installFailed(let detail):
                return "写入 /Applications 失败。\(detail)"
            case .authorizationCancelled:
                return "需要管理员授权才能装到「应用程序」文件夹，安装已取消。"
            case .verifyFailed:
                return "安装后没有在 /Applications 找到 \(InstallEngine.appName).app。"
            }
        }
    }

    private let queue = DispatchQueue(label: "com.yesir.installer.work")

    /// 执行安装。progress 与 completion 都保证回到主线程调用。
    func install(progress: @escaping (Double, String) -> Void,
                 completion: @escaping (Result<URL, Error>) -> Void) {
        queue.async {
            let report: (Double, String) -> Void = { value, text in
                DispatchQueue.main.async { progress(value, text) }
            }
            do {
                let url = try self.perform(report: report)
                DispatchQueue.main.async { completion(.success(url)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    // MARK: - 流程

    private func perform(report: (Double, String) -> Void) throws -> URL {
        report(0.04, "正在检查安装环境…")
        guard let payload = Bundle.main.url(forResource: "Payload", withExtension: "zip") else {
            throw Failure.payloadMissing
        }
        pause(0.4)

        report(0.16, "正在退出已在运行的 \(Self.appName)…")
        terminateRunningApp()
        pause(0.25)

        report(0.30, "正在解包应用…")
        let staging = try makeStagingDirectory()
        defer { try? FileManager.default.removeItem(at: staging) }

        try extract(payload: payload, into: staging)
        let source = staging.appendingPathComponent("\(Self.appName).app")
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw Failure.extractFailed("解包结果里没有 \(Self.appName).app")
        }
        report(0.52, "正在解包应用…")
        pause(0.2)

        report(0.66, "正在安装到「应用程序」文件夹…")
        try place(source: source, staging: staging)

        report(0.88, "正在做最后检查…")
        pause(0.35)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: Self.destinationPath, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw Failure.verifyFailed
        }

        report(1.0, "安装完成")
        return Self.destinationURL
    }

    /// 进度条要让人看得见，几个关键节点之间留一点停顿。
    private func pause(_ seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    // MARK: - 退出旧版本

    /// 覆盖正在运行的 app 会失败，也会让旧进程带着被替换掉的可执行文件继续跑。
    /// 先礼后兵：先发退出请求让它走 applicationWillTerminate（要放开键盘拦截），
    /// 赖着不走再强制结束。
    private func terminateRunningApp() {
        func running() -> [NSRunningApplication] {
            NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID)
                .filter { !$0.isTerminated }
        }

        var alive = running()
        guard !alive.isEmpty else { return }
        alive.forEach { $0.terminate() }

        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            alive = running()
            if alive.isEmpty { return }
            Thread.sleep(forTimeInterval: 0.15)
        }

        alive.forEach { $0.forceTerminate() }
        Thread.sleep(forTimeInterval: 0.5)
    }

    // MARK: - 解包

    private func makeStagingDirectory() throws -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("YesirInstaller-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func extract(payload: URL, into directory: URL) throws {
        let result = Shell.run(["/usr/bin/ditto", "-x", "-k", payload.path, directory.path])
        guard result.succeeded else {
            throw Failure.extractFailed(result.output)
        }
    }

    // MARK: - 写入 /Applications

    private func place(source: URL, staging: URL) throws {
        let scriptURL = staging.appendingPathComponent("install.sh")
        try installScript(source: source).write(to: scriptURL, atomically: true, encoding: .utf8)

        // 先按当前用户身份装。管理员账号对 /Applications 本来就有写权限，
        // 大多数机器一次就过，不用弹密码框。
        let direct = Shell.run(["/bin/sh", scriptURL.path])
        if direct.succeeded { return }

        // 走到这儿基本都是权限不足，这时才去要管理员授权。
        try placeWithAdminPrivileges(scriptPath: scriptURL.path, fallbackDetail: direct.output)
    }

    private func installScript(source: URL) -> String {
        let src = Shell.quote(source.path)
        let dst = Shell.quote(Self.destinationPath)
        // chown 只在提权执行时有意义：装完把归属还给当前用户，
        // 免得应用自己写偏好设置时遇到权限问题。
        return """
        #!/bin/sh
        set -e
        /bin/rm -rf \(dst)
        /usr/bin/ditto \(src) \(dst)
        /usr/bin/xattr -dr com.apple.quarantine \(dst) 2>/dev/null || true
        /usr/sbin/chown -R \(getuid()):\(getgid()) \(dst) 2>/dev/null || true
        exit 0
        """
    }

    private func placeWithAdminPrivileges(scriptPath: String, fallbackDetail: String) throws {
        let literal = AppleScript.stringLiteral(scriptPath)
        let source = "do shell script \"/bin/sh \" & quoted form of \(literal)"
            + " with administrator privileges"

        var errorInfo: NSDictionary?
        // NSAppleScript 不是线程安全的，授权对话框也必须在主线程弹出来。
        DispatchQueue.main.sync {
            _ = NSAppleScript(source: source)?.executeAndReturnError(&errorInfo)
        }

        guard let info = errorInfo else { return }

        let code = (info[NSAppleScript.errorNumber] as? Int) ?? 0
        // -128 是 AppleScript 的「用户取消」
        if code == -128 {
            throw Failure.authorizationCancelled
        }
        let detail = (info[NSAppleScript.errorMessage] as? String) ?? fallbackDetail
        throw Failure.installFailed(detail)
    }
}
