import Foundation

/// 极简的子进程执行封装。安装过程里的文件搬运交给 ditto / rm 这些系统命令做，
/// 比用 FileManager 逐项拷贝更可靠：ditto 会保留扩展属性和代码签名结构。
enum Shell {

    struct Result {
        let status: Int32
        /// stdout 和 stderr 合并后的内容，失败时用来报错
        let output: String

        var succeeded: Bool { status == 0 }
    }

    /// arguments[0] 是可执行文件的绝对路径，其余是参数。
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

        // 先读完再 wait，避免管道缓冲区写满导致子进程卡住
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let text = String(data: data, encoding: .utf8) ?? ""
        return Result(status: process.terminationStatus,
                      output: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 把路径包成 shell 单引号字面量，路径里有空格或中文都安全。
    static func quote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// AppleScript 相关的小工具。提权安装时要把脚本路径塞进 AppleScript 源码里。
enum AppleScript {

    /// 生成一个 AppleScript 字符串字面量（含首尾双引号）。
    static func stringLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"" + escaped + "\""
    }
}
