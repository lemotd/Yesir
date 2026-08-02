// swift-tools-version:6.0
import PackageDescription

// 两个可执行目标：
//   Yesir          —— 主程序，状态栏应用
//   YesirInstaller —— 图形安装器，把内嵌的 Yesir.app 装到 /Applications
let package = Package(
    name: "Yesir",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Yesir", targets: ["Yesir"]),
        .executable(name: "YesirInstaller", targets: ["YesirInstaller"])
    ],
    targets: [
        .executableTarget(
            name: "Yesir",
            path: "Sources/Yesir",
            swiftSettings: [
                // 使用 Swift 5 语言模式：本项目大量与 AppKit / CoreGraphics C API 交互，
                // Swift 6 的严格并发检查在这里只会带来噪音。
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "YesirInstaller",
            path: "Sources/YesirInstaller",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
