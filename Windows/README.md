# Yesir Awake — Windows 版

macOS 版 Yesir 的三个功能里，只有「保持亮屏」在 Windows 上跨过来了。另外两个（自动同意 AI 授权、清洁键盘）依赖 macOS 独有的 Accessibility API 和 `CGEventTap`，Windows 上没有等价物，得从零重写才能实现。

- 保持亮屏 —— 屏幕不熄、系统不待机、不进屏保
- 开机启动 —— 通过 `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` 注册
- 从「设置 → 应用」直接卸载 —— 安装时会注册 `HKCU\...\Uninstall\YesirAwake`

纯本地工具，不联网、不上传任何数据。要求 Windows 10 及以上，理论上 Windows 7 也能跑。

## 安装

拿到 `YesirInstaller.exe` 双击。安装到 `%LOCALAPPDATA%\Programs\YesirAwake\`，无需管理员权限。开始菜单会加一个「Yesir Awake」快捷方式，安装完成后自动启动，右下角通知区出现图标。

## 使用

托盘图标就是全部入口：

- 左键：切换保持亮屏
- 右键：弹菜单 —— 保持亮屏（勾选即开）、开机启动（勾选即注册自启）、退出

## 保持亮屏的实现

一次 `SetThreadExecutionState(ES_CONTINUOUS | ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED)` 搞定：

- `ES_CONTINUOUS` —— 状态持续到显式清除
- `ES_DISPLAY_REQUIRED` —— 显示器保持点亮，同时重置空闲计时器，屏保和自动锁屏都无从触发
- `ES_SYSTEM_REQUIRED` —— 阻止系统进入睡眠

三位一起给等价于 macOS 版的三层恒定（`IOPMAssertion` × 2 + 用户活动上报）。Windows 里不需要额外定时器，`DISPLAY_REQUIRED` 已经涵盖了屏保抑制。

拦不住的情况：合盖休眠、电量过低的强制睡眠、企业 MDM 下发的立即锁屏。

## 卸载

从「设置 → 应用」找到「Yesir Awake」点卸载；或直接跑安装目录里的 `YesirUninstaller.exe`。会做的事：

1. 停掉正在跑的 YesirAwake
2. 删掉开始菜单快捷方式
3. 清掉 `HKCU\...\Run` 里的开机自启项
4. 清掉 `HKCU\...\Uninstall\YesirAwake` 这条卸载注册项自己
5. 派一个 detached 的 `cmd.exe` 延迟 2 秒把安装目录整个 `rmdir /s /q`（因为 exe 不能删自己所在的目录，得让 cmd 在我们退出之后再动手）

## 从源码构建

需要 Rust 稳定版工具链（作者本人机器上跑的是 1.97.0）：

```powershell
# 装 Rust: https://rustup.rs
# 然后一条命令打出「双击即装」的 YesirInstaller.exe
powershell -ExecutionPolicy Bypass -File .\pack.ps1
```

产物：`target\release\YesirInstaller.exe`（约 480 KB，同时内嵌了 YesirAwake 和 YesirUninstaller）。

如果只想编本体不打安装器：

```powershell
cargo build --release --bin YesirAwake
```

## 项目结构

```
Windows/
  Cargo.toml            两个 bin + installer feature 的声明
  build.rs              installer feature 启用时，把两个 payload 拷到 OUT_DIR
  pack.ps1              编 YesirAwake → 编 YesirUninstaller → 编 YesirInstaller
  src/
    main.rs                       YesirAwake 本体（托盘 + 保持亮屏 + 开机启动）
    bin/YesirInstaller.rs         安装器（内嵌两个 payload）
    bin/YesirUninstaller.rs       卸载器（自删除 + 清注册表）
```

## 已知限制

- 图标：目前用系统默认的 `IDI_APPLICATION`，没做自绘 —— 托盘上看起来是通用应用图标。要换成一个能反映开关状态的图标，需要嵌一份 `.ico` 资源。
- 快捷键：macOS 版有 `⌥⌘K` 全局快捷键切换清洁模式；Windows 这边只有「保持亮屏」这一个功能，暂时没做全局快捷键。
- 签名：编出来的 exe 未签名，第一次运行时 SmartScreen 可能拦截，选「更多信息 → 仍要运行」即可。要正式分发得买代码签名证书。
