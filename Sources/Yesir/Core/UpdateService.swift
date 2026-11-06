import AppKit

/// 软件更新：从公开的 GitHub 发布仓库取最新版本，下载、验签，然后原地替换自己。
///
/// 为什么单独开一个公开仓库放产物：源码仓库是私有的，私有仓库的 Release 资产必须
/// 带 token 才能下载，而 token 放进客户端等于把仓库读权限发出去，还会过期。
///
/// 为什么不弹窗提醒：状态栏工具的更新不紧急。后台静默查，查到了只在快捷面板的
/// 「设置…」和设置侧栏的「关于」上点一个小红点，用户自己进去点「立即更新」。
///
/// 为什么原地替换而不是下 dmg 让用户重装一遍：TCC 把辅助功能／屏幕录制的授权记录
/// 绑在「安装路径 + 签名身份」上。路径不动、还是同一张 Developer ID 证书签出来的，
/// 升级完用户不用重新授权；换成让用户自己装，每次升级都要再走一遍授权。
final class UpdateService: ObservableObject {

    static let shared = UpdateService()

    /// 状态变化广播。给不方便直接订阅 ObservableObject 的地方用（快捷面板的红点）。
    static let didChangeState = Notification.Name("YesirUpdateDidChangeState")

    /// 公开的发布仓库，只放 dmg 和 zip，不放源码。
    static let releaseRepo = "lemotd/Yesir-releases"
    static let releasesPage = "https://github.com/\(releaseRepo)/releases/latest"

    /// 查的是发布仓库里一份静态的 latest.json，不是 GitHub 的 Release 接口。
    ///
    /// 为什么不用 api.github.com：匿名请求是 60 次/小时，而且按出口 IP 算。
    /// 办公网里一堆人共用一个出口，额度被别的工具用光之后我们这一轮就查不到了
    /// ——自升级会变成时灵时不灵。raw 这条是 CDN，不受那个额度限制。
    ///
    /// 代价是 CDN 有大约 5 分钟缓存，刚发的版本不会立刻被看到，这对更新无所谓。
    private static let latestManifestURL =
        "https://raw.githubusercontent.com/\(releaseRepo)/main/latest.json"

    /// 整条链路的安全锚点：更新包必须由这张 Developer ID 证书签出来、bundle id 也得对上，
    /// 才允许装。下载地址被劫持、仓库被人塞了别的包，都会在这一步被拦住。
    private static let teamID = "FC3AYUKWVF"
    private static let expectedBundleID = "com.yesir.statusbar"
    private static let appName = "Yesir"

    /// 后台检查间隔。更新不紧急，查太勤没意义，还会撞上 GitHub 对匿名请求的限流。
    private static let checkInterval: TimeInterval = 6 * 3600
    /// 启动后延迟这么久才查第一次：不跟启动抢资源，也避开刚开机还没连上网的那几秒。
    private static let firstCheckDelay: TimeInterval = 15

    // MARK: - 状态

    struct Release: Equatable {
        let version: String
        let notes: String
        let downloadURL: URL
        let byteCount: Int64
    }

    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case found(Release)
        case downloading(Double)
        case verifying
        case installing
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle

    private let prefs = Preferences.shared
    private let work = DispatchQueue(label: "com.yesir.update.work")
    private var scheduled: Timer?
    private var progressPoll: Timer?

    private init() {}

    // MARK: - 给界面读的

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// 正在跑网络或安装动作，期间按钮要禁用。
    var isBusy: Bool {
        switch phase {
        case .checking, .downloading, .verifying, .installing: return true
        case .idle, .upToDate, .found, .failed:                return false
        }
    }

    /// 查到了新版本，而且用户还没在「关于」页看见过它 —— 红点就是这个条件。
    var hasUnseenUpdate: Bool {
        guard case .found(let release) = phase else { return false }
        return release.version != prefs.updateSeenVersion
    }

    var foundRelease: Release? {
        guard case .found(let release) = phase else { return nil }
        return release
    }

    var statusTitle: String {
        switch phase {
        // 启动后还没检查时也按「最新」说，副标题里的「上次检查 / 还没检查过」交代实情
        case .idle:                  return "已是最新版本"
        case .checking:              return "正在检查…"
        case .upToDate:              return "已是最新版本"
        case .found(let release):    return "有新版本 \(release.version)"
        case .downloading(let done): return "正在下载…\(Int(done * 100))%"
        case .verifying:             return "正在校验更新包的签名…"
        case .installing:            return "即将重启完成更新"
        case .failed:                return "更新失败"
        }
    }

    var statusDetail: String? {
        switch phase {
        case .idle, .upToDate:
            return lastCheckDescription
        case .found(let release):
            guard release.byteCount > 0 else { return "当前 \(currentVersion)" }
            let size = ByteCountFormatter.string(fromByteCount: release.byteCount, countStyle: .file)
            return "当前 \(currentVersion) · 安装包 \(size)"
        case .installing:
            return "替换完会自己启动起来，辅助功能授权不用重新给"
        case .failed(let reason):
            return reason
        case .checking, .downloading, .verifying:
            return nil
        }
    }

    private var lastCheckDescription: String? {
        guard let last = prefs.updateLastCheckAt else { return "还没检查过" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.doesRelativeDateFormatting = true
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return "上次检查：\(formatter.string(from: last))"
    }

    // MARK: - 对外动作

    /// 装上后台检查。没有开关可以关掉它：检查只是一个不带任何设备信息的匿名 GET，
    /// 查到了也不弹窗，只点一个红点。
    func startBackgroundChecks() {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.firstCheckDelay) { [weak self] in
            self?.checkIfStale()
        }

        let timer = Timer(timeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            self?.checkIfStale()
        }
        timer.tolerance = 300
        RunLoop.main.add(timer, forMode: .common)
        scheduled = timer
    }

    /// 距上次检查超过一个间隔才真的发请求。打开设置这种顺手触发的场合用它，
    /// 免得反复开关设置就反复打 GitHub。
    func checkIfStale() {
        if let last = prefs.updateLastCheckAt,
           Date().timeIntervalSince(last) < Self.checkInterval {
            return
        }
        check(manual: false)
    }

    /// 「检查更新」按钮。失败会写在界面上，和后台静默检查不一样。
    func checkNow() {
        check(manual: true)
    }

    /// 「立即更新」按钮。
    func installFoundRelease() {
        guard case .found(let release) = phase else { return }
        download(release)
    }

    /// 用户在「关于」页看见这个版本了，红点可以灭了。
    func markFoundReleaseSeen() {
        guard case .found(let release) = phase else { return }
        guard prefs.updateSeenVersion != release.version else { return }
        prefs.updateSeenVersion = release.version
        notifyChanged()
    }

    func openReleasesPage() {
        guard let url = URL(string: Self.releasesPage) else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - 检查

    private func check(manual: Bool) {
        guard !isBusy else { return }
        guard let url = URL(string: Self.latestManifestURL) else { return }

        setPhase(.checking)

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // 只写应用名：版本号、机型、机器标识一个都不发。
        request.setValue("Yesir", forHTTPHeaderField: "User-Agent")

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            self.prefs.updateLastCheckAt = Date()

            if let error {
                self.endCheck(manual: manual, failure: "连不上 GitHub：\(error.localizedDescription)")
                return
            }
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                self.endCheck(manual: manual, failure: Self.describe(statusCode: http.statusCode))
                return
            }
            guard let data, let release = Self.parseManifest(data) else {
                self.endCheck(manual: manual, failure: "读不懂发布仓库里的 latest.json")
                return
            }
            guard Self.version(release.version, isNewerThan: self.currentVersion) else {
                DispatchQueue.main.async { self.setPhase(.upToDate) }
                return
            }

            DispatchQueue.main.async {
                ActivityLog.shared.log("发现新版本 \(release.version)", level: .info)
                self.setPhase(.found(release))
            }
        }.resume()
    }

    /// 后台检查失败不写进界面也不记日志 —— 没网、在飞机上都会失败，
    /// 把这些写进「最近动作」只是噪音。手动点的才要给个说法。
    private func endCheck(manual: Bool, failure: String) {
        DispatchQueue.main.async {
            self.setPhase(manual ? .failed(failure) : .idle)
        }
    }

    private static func describe(statusCode: Int) -> String {
        switch statusCode {
        case 404: return "发布仓库里还没有正式发布"
        case 403, 429: return "GitHub 暂时限流了，过一会儿再试"
        default: return "GitHub 返回 \(statusCode)"
        }
    }

    // MARK: - 解析

    /// 发布仓库根目录那份 latest.json，由 `make publish` 生成。
    /// 下载地址直接写在里面，不再去猜 Release 的资产名。
    private struct Manifest: Decodable {
        let version: String
        let url: URL
        let size: Int64?
        let notes: String?
    }

    private static func parseManifest(_ data: Data) -> Release? {
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { return nil }

        let version = manifest.version.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
        guard !version.isEmpty else { return nil }

        // 下载地址必须还在 GitHub 上。真正挡住"装进来一个别人的包"的是后面的验签，
        // 这一步只是别让 latest.json 有本事把 Yesir 变成一个任意地址的下载器。
        guard isTrustedDownload(manifest.url) else { return nil }

        return Release(
            version: version,
            notes: (manifest.notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            downloadURL: manifest.url,
            byteCount: manifest.size ?? 0
        )
    }

    private static func isTrustedDownload(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return host == "github.com"
            || host.hasSuffix(".github.com")
            || host.hasSuffix(".githubusercontent.com")
    }

    /// 三段式版本号比较，段数不等时短的那个按 0 补齐（1.6 == 1.6.0）。
    static func version(_ lhs: String, isNewerThan rhs: String) -> Bool {
        let left = numericSegments(lhs)
        let right = numericSegments(rhs)
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            if a != b { return a > b }
        }
        return false
    }

    private static func numericSegments(_ version: String) -> [Int] {
        version.split(separator: ".").map { segment in
            Int(segment.prefix(while: { $0.isNumber })) ?? 0
        }
    }

    // MARK: - 下载

    private func download(_ release: Release) {
        guard let target = Self.installedBundle else {
            setPhase(.failed("当前这份 Yesir 不是从 .app 里跑起来的，自升级不可用"))
            return
        }

        setPhase(.downloading(0))

        var request = URLRequest(url: release.downloadURL)
        request.timeoutInterval = 60
        request.setValue("Yesir", forHTTPHeaderField: "User-Agent")

        let task = URLSession.shared.downloadTask(with: request) { [weak self] location, response, error in
            guard let self else { return }
            self.stopProgressPoll()

            if let error {
                self.fail("下载失败：\(error.localizedDescription)")
                return
            }
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                self.fail("下载失败：GitHub 返回 \(http.statusCode)")
                return
            }
            guard let location else {
                self.fail("下载失败：没拿到文件")
                return
            }

            // 回调一返回，系统就会删掉这个临时文件，必须在这里同步搬走。
            let staging: URL
            let archive: URL
            do {
                staging = try Self.makeStagingDirectory()
                archive = staging.appendingPathComponent("\(Self.appName)-\(release.version).zip")
                try FileManager.default.moveItem(at: location, to: archive)
            } catch {
                self.fail("下载失败：\(error.localizedDescription)")
                return
            }

            self.work.async {
                self.installDownloaded(archive: archive, staging: staging, target: target)
            }
        }

        startProgressPoll(task)
        task.resume()
    }

    /// 下载进度用轮询读 URLSessionTask.progress，不单独实现一套 delegate：
    /// 界面上只需要一个百分比，0.25 秒刷一次够了。
    private func startProgressPoll(_ task: URLSessionTask) {
        stopProgressPoll()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self, weak task] _ in
            guard let self, let task else { return }
            guard case .downloading = self.phase else { return }
            self.setPhase(.downloading(task.progress.fractionCompleted))
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        progressPoll = timer
    }

    private func stopProgressPoll() {
        DispatchQueue.main.async {
            self.progressPoll?.invalidate()
            self.progressPoll = nil
        }
    }

    // MARK: - 校验与安装

    private struct Failure: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    private func installDownloaded(archive: URL, staging: URL, target: URL) {
        do {
            DispatchQueue.main.async { self.setPhase(.verifying) }

            let unpacked = staging.appendingPathComponent("unpacked", isDirectory: true)
            try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: true)
            let extracted = Subprocess.run(["/usr/bin/ditto", "-x", "-k", archive.path, unpacked.path])
            guard extracted.succeeded else {
                throw Failure(text: "解包失败：\(extracted.output)")
            }

            let app = unpacked.appendingPathComponent("\(Self.appName).app")
            guard FileManager.default.fileExists(atPath: app.path) else {
                throw Failure(text: "更新包里没有 \(Self.appName).app")
            }

            try Self.verifySignature(of: app)
            try Self.verifyGatekeeper(app)

            // 包里的版本号也要对得上：tag 写错、传错资产的情况下，
            // 这一步能挡住「升级完还是旧版本」甚至降级。
            let packaged = Self.shortVersion(ofBundleAt: app)
            guard let packaged, Self.version(packaged, isNewerThan: currentVersion) else {
                throw Failure(text: "更新包里的版本（\(packaged ?? "未知")）不比当前的新，已放弃")
            }

            try launchReplacer(source: app, target: target, staging: staging)

            DispatchQueue.main.async {
                ActivityLog.shared.log("更新包校验通过，正在重启完成更新", level: .action)
                self.setPhase(.installing)
                // 替换脚本在等这个进程退出，留一瞬间让界面显示上面那句话
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    NSApp.terminate(nil)
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: staging)
            fail(error.localizedDescription)
        }
    }

    /// 只认自己那张 Developer ID 证书签出来的包。这是整条链路里唯一真正挡住
    /// 「装进来一个别人的 app」的一步，比校验 SHA256 更关键 —— 哈希值和包都来自
    /// 同一个地方，源被换掉的时候两者会一起被换。
    private static func verifySignature(of app: URL) throws {
        let requirement = "anchor apple generic"
            + " and identifier \"\(expectedBundleID)\""
            + " and certificate leaf[subject.OU] = \"\(teamID)\""
        let result = Subprocess.run([
            "/usr/bin/codesign", "--verify", "--deep", "--strict",
            "-R", "=" + requirement, app.path
        ])
        guard result.succeeded else {
            throw Failure(text: "更新包的签名不对，已放弃安装。\(result.output)")
        }
    }

    /// 顺带确认这份包真的公证过了。发版链路恒定公证，这里过不去说明包不对。
    private static func verifyGatekeeper(_ app: URL) throws {
        let result = Subprocess.run(["/usr/sbin/spctl", "--assess", "--type", "exec", app.path])
        guard result.succeeded else {
            throw Failure(text: "更新包没有通过 Gatekeeper 校验（可能未公证），已放弃安装。")
        }
    }

    private static func shortVersion(ofBundleAt app: URL) -> String? {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let dict = try? PropertyListSerialization.propertyList(
                  from: data, options: [], format: nil) as? [String: Any]
        else { return nil }
        return dict["CFBundleShortVersionString"] as? String
    }

    // MARK: - 替换自己

    /// 自己不能替换正在运行的自己，所以把替换交给一个脚本：它先等这个进程退出，
    /// 再把新版本搬到原位，最后重新启动起来。
    ///
    /// 搬运用 mv + ditto 而不是先 rm：先把旧版移成备份，新版落地成功才删备份，
    /// 中途失败就把备份挪回去。最坏的结果是停在旧版本，不会把用户的应用弄丢。
    private func launchReplacer(source: URL, target: URL, staging: URL) throws {
        let script = staging.appendingPathComponent("replace.sh")
        try replacerScript(source: source, target: target, staging: staging)
            .write(to: script, atomically: true, encoding: .utf8)

        if Self.needsElevation(for: target) {
            try Self.spawnElevated(script: script.path)
        } else {
            try Self.spawnDetached(script: script.path)
        }
    }

    private func replacerScript(source: URL, target: URL, staging: URL) -> String {
        let pid = ProcessInfo.processInfo.processIdentifier
        let src = Subprocess.quote(source.path)
        let dst = Subprocess.quote(target.path)
        let backup = Subprocess.quote(target.path + ".old")
        let stage = Subprocess.quote(staging.path)
        let owner = "\(getuid()):\(getgid())"

        return """
        #!/bin/sh
        # Yesir 自升级用的替换脚本，由 Yesir 自己写出并启动，装完连自己一起删掉。
        set -u

        # 等旧进程退出，最多等 15 秒
        i=0
        while kill -0 \(pid) 2>/dev/null; do
            i=$((i + 1))
            [ "$i" -gt 150 ] && break
            sleep 0.1
        done

        /bin/rm -rf \(backup)
        if ! /bin/mv \(dst) \(backup); then
            /usr/bin/open \(dst)
            exit 1
        fi

        if /usr/bin/ditto \(src) \(dst); then
            /usr/bin/xattr -dr com.apple.quarantine \(dst) 2>/dev/null || true
            # 提权执行时把归属还给用户，免得应用自己写配置时遇到权限问题
            /usr/sbin/chown -R \(owner) \(dst) 2>/dev/null || true
            /bin/rm -rf \(backup)
        else
            # 回滚：宁可停在旧版本，也不能让用户没了应用
            /bin/rm -rf \(dst)
            /bin/mv \(backup) \(dst)
        fi

        # 以 root 跑的时候不能直接 open，那样新版本会以 root 身份启动
        if [ "$(/usr/bin/id -u)" = "0" ]; then
            /bin/launchctl asuser \(getuid()) /usr/bin/open \(dst)
        else
            /usr/bin/open \(dst)
        fi

        /bin/rm -rf \(stage)
        exit 0
        """
    }

    /// /Applications 对管理员账号本来就可写，绝大多数机器不需要提权。
    /// 搬运只动 .app 这一层，所以判断的是父目录，不是 bundle 里的文件。
    private static func needsElevation(for target: URL) -> Bool {
        !FileManager.default.isWritableFile(atPath: target.deletingLastPathComponent().path)
    }

    /// nohup + & 把脚本甩给 launchd 收养，Yesir 退出不会把它带走。
    private static func spawnDetached(script: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "nohup /bin/sh \(quote(script)) >/dev/null 2>&1 &"]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(text: "启动替换脚本失败")
        }
    }

    /// 装在不可写的位置时才走这条路，会弹系统的管理员密码框。
    /// 同样要 nohup + &：`do shell script` 否则会一直等脚本结束，而脚本在等我们退出。
    private static func spawnElevated(script: String) throws {
        let literal = appleScriptLiteral("nohup /bin/sh \(quote(script)) >/dev/null 2>&1 &")
        let source = "do shell script \(literal) with administrator privileges"

        var errorInfo: NSDictionary?
        // NSAppleScript 不是线程安全的，授权对话框也必须在主线程弹
        DispatchQueue.main.sync {
            _ = NSAppleScript(source: source)?.executeAndReturnError(&errorInfo)
        }

        guard let info = errorInfo else { return }
        // -128 是 AppleScript 的「用户取消」
        if (info[NSAppleScript.errorNumber] as? Int) == -128 {
            throw Failure(text: "需要管理员授权才能替换这个位置的应用，更新已取消。")
        }
        let detail = (info[NSAppleScript.errorMessage] as? String) ?? "未知原因"
        throw Failure(text: "提权失败：\(detail)")
    }

    private static func appleScriptLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"" + escaped + "\""
    }

    private static func quote(_ path: String) -> String {
        Subprocess.quote(path)
    }

    // MARK: - 杂项

    /// 自己所在的 .app。开发时直跑二进制没有 bundle，那种情况下不提供自升级。
    private static var installedBundle: URL? {
        let url = Bundle.main.bundleURL
        guard url.pathExtension == "app" else { return nil }
        return url
    }

    private static func makeStagingDirectory() throws -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("YesirUpdate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func fail(_ message: String) {
        DispatchQueue.main.async {
            ActivityLog.shared.log("更新失败：\(message)", level: .warn)
            self.setPhase(.failed(message))
        }
    }

    private func setPhase(_ next: Phase) {
        if Thread.isMainThread {
            apply(next)
        } else {
            DispatchQueue.main.async { self.apply(next) }
        }
    }

    private func apply(_ next: Phase) {
        guard phase != next else { return }
        phase = next
        NotificationCenter.default.post(name: Self.didChangeState, object: nil)
    }

    private func notifyChanged() {
        objectWillChange.send()
        NotificationCenter.default.post(name: Self.didChangeState, object: nil)
    }
}

// MARK: - 子进程

/// 极简的子进程封装。文件搬运和签名校验都交给系统命令做：ditto 会完整保留扩展属性
/// 和代码签名结构，codesign / spctl 的判断也只有它们自己说得准。
private enum Subprocess {

    struct Result {
        let status: Int32
        let output: String
        var succeeded: Bool { status == 0 }
    }

    static func run(_ arguments: [String]) -> Result {
        guard let executable = arguments.first else {
            return Result(status: -1, output: "没有给出要执行的命令")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = Array(arguments.dropFirst())

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()
        } catch {
            return Result(status: -1, output: error.localizedDescription)
        }

        // 先读完再 wait，避免管道缓冲区写满把子进程卡死
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let text = String(data: data, encoding: .utf8) ?? ""
        return Result(status: process.terminationStatus,
                      output: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 包成 shell 单引号字面量，路径里有空格或中文都安全。
    static func quote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
