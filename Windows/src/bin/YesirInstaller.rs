// YesirInstaller —— Yesir Awake 的图形安装器。
//
// 做的事：
//   1) 用 MessageBox 让用户确认「安装到 %LOCALAPPDATA%\Programs\YesirAwake」
//   2) 如已有旧进程在跑，taskkill 掉；创建目录、写出 YesirAwake.exe
//      和 YesirUninstaller.exe 两个 exe
//   3) 在 HKCU\...\Uninstall\YesirAwake 注册卸载入口，让 Windows
//      「应用和功能」能查到并调用卸载器
//   4) 尽力（best-effort）在开始菜单里放一个快捷方式
//   5) 启动新安装的 YesirAwake，MessageBox 汇报结果
//
// 两个 payload（YesirAwake.exe 和 YesirUninstaller.exe）在编译期就嵌进
// 二进制里了，由 build.rs 从 YESIR_PAYLOAD / YESIR_UNINSTALLER_PAYLOAD
// 指向的路径拷到 OUT_DIR，再由这里 include_bytes! 收进来。pack.ps1 会
// 按序把两个 exe 编出来并设置这两个环境变量。

#![windows_subsystem = "windows"]

use std::path::{Path, PathBuf};

use windows_sys::Win32::Foundation::ERROR_SUCCESS;
use windows_sys::Win32::System::Registry::{
    RegCloseKey, RegCreateKeyExW, RegSetValueExW, HKEY, HKEY_CURRENT_USER, KEY_SET_VALUE,
    REG_DWORD, REG_OPTION_NON_VOLATILE, REG_SZ,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    MessageBoxW, IDOK, MB_ICONERROR, MB_ICONINFORMATION, MB_OK, MB_OKCANCEL,
};

/// YesirAwake 的字节。build.rs 已经把它拷到 $OUT_DIR/payload.bin。
const PAYLOAD_APP: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/payload.bin"));
/// YesirUninstaller 的字节。同上。
const PAYLOAD_UNINSTALLER: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/uninstaller.bin"));

const APP_NAME: &str = "YesirAwake";
const APP_EXE: &str = "YesirAwake.exe";
const UNINSTALLER_EXE: &str = "YesirUninstaller.exe";
const DISPLAY_NAME: &str = "Yesir Awake";
const DISPLAY_VERSION: &str = env!("CARGO_PKG_VERSION");
const PUBLISHER: &str = "lemotd";
const TITLE: &str = "Yesir Awake 安装";

/// 「应用和功能」里显示的卸载条目在这里注册。用 HKCU 而不是 HKLM，
/// 免管理员权限，也只作用于当前用户。
const UNINSTALL_KEY: &str = "Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\YesirAwake";

fn to_wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

fn msg(title: &str, body: &str, flags: u32) -> i32 {
    unsafe {
        MessageBoxW(
            std::ptr::null_mut(),
            to_wide(body).as_ptr(),
            to_wide(title).as_ptr(),
            flags,
        )
    }
}

/// 目标安装目录 —— 用户级、免管理员权限。
///
/// 选 `%LOCALAPPDATA%\Programs\<app>` 是 Windows 上「用户级 install」的
/// 惯例位置（Squirrel、GitHub Desktop、VS Code User Setup 都是这里）。
/// 相比 `Program Files`，好处是不用 UAC，坏处是每个 Windows 账户各装一份。
fn install_dir() -> Option<PathBuf> {
    std::env::var_os("LOCALAPPDATA")
        .map(|v| PathBuf::from(v).join("Programs").join(APP_NAME))
}

fn main() {
    // 两个 payload 都不能为空。任何一个空说明 pack.ps1 那一步没跑对，
    // 宁可让安装器早死，也别装出一个坏东西。
    if PAYLOAD_APP.is_empty() || PAYLOAD_UNINSTALLER.is_empty() {
        msg(
            TITLE,
            "安装器损坏：内嵌的 payload 为空。\n请重新用 pack.ps1 打包。",
            MB_OK | MB_ICONERROR,
        );
        return;
    }

    let dir = match install_dir() {
        Some(d) => d,
        None => {
            msg(
                TITLE,
                "找不到 LOCALAPPDATA 环境变量，安装无法继续。",
                MB_OK | MB_ICONERROR,
            );
            return;
        }
    };

    let confirm = format!(
        "将把 {} 安装到：\n\n{}\n\n安装完成后会自动启动，且可以从「设置 → 应用」里卸载。是否继续？",
        DISPLAY_NAME,
        dir.display()
    );
    if msg(TITLE, &confirm, MB_OKCANCEL | MB_ICONINFORMATION) != IDOK {
        return;
    }

    // 若已有旧实例在跑，先杀掉 —— 否则文件被占用无法覆盖。
    let _ = std::process::Command::new("taskkill")
        .args(["/F", "/IM", APP_EXE])
        .output();
    std::thread::sleep(std::time::Duration::from_millis(400));

    if let Err(e) = std::fs::create_dir_all(&dir) {
        msg(
            TITLE,
            &format!("创建目录失败：\n{}\n\n{}", dir.display(), e),
            MB_OK | MB_ICONERROR,
        );
        return;
    }

    // 写 YesirAwake.exe
    let app_target = dir.join(APP_EXE);
    if let Err(e) = std::fs::write(&app_target, PAYLOAD_APP) {
        msg(
            TITLE,
            &format!("写入 {} 失败：\n{}", app_target.display(), e),
            MB_OK | MB_ICONERROR,
        );
        return;
    }

    // 写 YesirUninstaller.exe
    let uninst_target = dir.join(UNINSTALLER_EXE);
    if let Err(e) = std::fs::write(&uninst_target, PAYLOAD_UNINSTALLER) {
        // 卸载器写失败不视为致命错误，主程序已经装好了，只是走不了
        // 「设置 → 应用」的卸载入口。让用户知道即可。
        msg(
            TITLE,
            &format!(
                "写入 {} 失败：{}\n\n主程序已装好，但无法通过「应用和功能」卸载。\n\
                 手动卸载：结束程序 → 删除 {}",
                uninst_target.display(),
                e,
                dir.display()
            ),
            MB_OK | MB_ICONERROR,
        );
        return;
    }

    // 注册 Uninstall 键，让 Windows「应用和功能」找到我们。
    let uninstall_registered = unsafe { register_uninstall_entry(&dir, &uninst_target) }.is_ok();

    // 开始菜单快捷方式，失败不阻塞主流程。
    let shortcut_ok = create_start_menu_shortcut(&app_target).is_ok();

    // 启动新装的 exe。spawn 只是「fork」，不等它，安装器立刻回到 MessageBox。
    let launched = std::process::Command::new(&app_target).spawn().is_ok();

    let mut body = format!(
        "{} 已安装到：\n{}",
        DISPLAY_NAME,
        app_target.display()
    );
    if shortcut_ok {
        body.push_str("\n\n开始菜单里已加入「Yesir Awake」快捷方式。");
    }
    if uninstall_registered {
        body.push_str("\n可从「设置 → 应用」找到并卸载。");
    }
    if launched {
        body.push_str("\n程序已启动 —— 看屏幕右下角通知区。");
    } else {
        body.push_str("\n\n注意：自动启动失败，请手工到安装目录里双击运行。");
    }
    msg(TITLE, &body, MB_OK | MB_ICONINFORMATION);
}

/// 写 HKCU\...\Uninstall\YesirAwake 键。
///
/// Windows「应用和功能」/「程序和功能」会扫描 HKLM 和 HKCU 的 Uninstall
/// 子树，把每一项显示为可卸载条目。我们只需要摆几个规定的 value：
///
/// - DisplayName / DisplayVersion / Publisher：显示信息
/// - InstallLocation：安装路径
/// - UninstallString：Windows 触发卸载时执行的命令
/// - NoModify / NoRepair：这个应用不支持「修改 / 修复」，用 DWORD 1 声明
unsafe fn register_uninstall_entry(
    install_dir: &Path,
    uninstaller_path: &Path,
) -> Result<(), ()> {
    let key_path = to_wide(UNINSTALL_KEY);
    let mut hkey: HKEY = std::ptr::null_mut();
    let mut disposition: u32 = 0;
    let rc = RegCreateKeyExW(
        HKEY_CURRENT_USER,
        key_path.as_ptr(),
        0,
        std::ptr::null_mut(),
        REG_OPTION_NON_VOLATILE,
        KEY_SET_VALUE,
        std::ptr::null(),
        &mut hkey,
        &mut disposition,
    );
    if rc != ERROR_SUCCESS {
        return Err(());
    }

    let ok = write_sz(hkey, "DisplayName", DISPLAY_NAME).is_ok()
        && write_sz(hkey, "DisplayVersion", DISPLAY_VERSION).is_ok()
        && write_sz(hkey, "Publisher", PUBLISHER).is_ok()
        && write_sz(hkey, "InstallLocation", &install_dir.to_string_lossy()).is_ok()
        && write_sz(
            hkey,
            "UninstallString",
            &format!("\"{}\"", uninstaller_path.to_string_lossy()),
        )
        .is_ok()
        && write_dword(hkey, "NoModify", 1).is_ok()
        && write_dword(hkey, "NoRepair", 1).is_ok();

    RegCloseKey(hkey);
    if ok { Ok(()) } else { Err(()) }
}

unsafe fn write_sz(hkey: HKEY, name: &str, value: &str) -> Result<(), ()> {
    let name_w = to_wide(name);
    let value_w: Vec<u16> = value.encode_utf16().chain(std::iter::once(0)).collect();
    let byte_len = (value_w.len() * std::mem::size_of::<u16>()) as u32;
    let rc = RegSetValueExW(
        hkey,
        name_w.as_ptr(),
        0,
        REG_SZ,
        value_w.as_ptr() as *const u8,
        byte_len,
    );
    if rc == ERROR_SUCCESS { Ok(()) } else { Err(()) }
}

unsafe fn write_dword(hkey: HKEY, name: &str, value: u32) -> Result<(), ()> {
    let name_w = to_wide(name);
    let bytes = value.to_le_bytes();
    let rc = RegSetValueExW(
        hkey,
        name_w.as_ptr(),
        0,
        REG_DWORD,
        bytes.as_ptr(),
        bytes.len() as u32,
    );
    if rc == ERROR_SUCCESS { Ok(()) } else { Err(()) }
}

/// 在开始菜单 → 程序 下面放一个 .lnk。
///
/// 用 PowerShell + WScript.Shell 起 COM，写快捷方式。相比在 Rust 里直接
/// 调 IShellLinkW + IPersistFile 的裸 COM vtable，这种做法：
///   - 依赖 PowerShell（Win7+ 一直预装）而不是几十行 unsafe COM 骨架
///   - 失败也只是「没有开始菜单快捷方式」，可以直接被忽略
///
/// 把脚本写到临时文件而不是 -Command 内联，是为了绕开 PowerShell 命令行
/// 里各种转义地雷；-ExecutionPolicy Bypass 显式带上，即便机器策略默认
/// 是 Restricted 也能跑（命令行参数优先级更高）。
fn create_start_menu_shortcut(target: &Path) -> std::io::Result<()> {
    let target_str = target.to_string_lossy().replace('\'', "''");
    let dir_str = target
        .parent()
        .map(|p| p.to_string_lossy().replace('\'', "''"))
        .unwrap_or_default();

    let script = format!(
        "$path = [Environment]::GetFolderPath('Programs') + '\\{name}.lnk'\n\
         $wsh = New-Object -ComObject WScript.Shell\n\
         $sc = $wsh.CreateShortcut($path)\n\
         $sc.TargetPath = '{target}'\n\
         $sc.WorkingDirectory = '{dir}'\n\
         $sc.Description = 'Yesir Awake — 保持亮屏'\n\
         $sc.Save()\n",
        name = DISPLAY_NAME,
        target = target_str,
        dir = dir_str,
    );

    let tmp = std::env::temp_dir().join("yesir-awake-shortcut.ps1");
    std::fs::write(&tmp, script)?;

    let status = std::process::Command::new("powershell")
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
        ])
        .arg(&tmp)
        .status()?;

    let _ = std::fs::remove_file(&tmp);

    if status.success() {
        Ok(())
    } else {
        Err(std::io::Error::new(
            std::io::ErrorKind::Other,
            format!("powershell exited with {:?}", status.code()),
        ))
    }
}
