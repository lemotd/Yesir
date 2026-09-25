// YesirUninstaller —— 与安装器成对的卸载器。
//
// 做的事：
//   1) MessageBox 确认
//   2) taskkill 掉正在跑的 YesirAwake
//   3) 删掉开始菜单里的快捷方式（如果有）
//   4) 清掉 HKCU\...\Run 里的自启项（如果有）
//   5) 清掉 HKCU\...\Uninstall\YesirAwake 这条卸载注册项自己
//   6) 后台派一个 cmd.exe 延迟 2 秒把安装目录整个 rmdir —— 这是解决
//      「exe 不能删自己所在目录」的经典办法
//   7) MessageBox 汇报，然后 exit（此时 cmd 还在数秒）
//
// 它不长期驻留、没有 UI 线程、没有系统托盘 —— 就是几个 MessageBox 加一堆
// 系统调用。

#![windows_subsystem = "windows"]

use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};

use windows_sys::Win32::Foundation::ERROR_SUCCESS;
use windows_sys::Win32::System::LibraryLoader::GetModuleFileNameW;
use windows_sys::Win32::System::Registry::{
    RegCloseKey, RegDeleteKeyW, RegDeleteValueW, RegOpenKeyExW, HKEY, HKEY_CURRENT_USER,
    KEY_SET_VALUE,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    MessageBoxW, IDOK, MB_ICONERROR, MB_ICONINFORMATION, MB_ICONWARNING, MB_OK, MB_OKCANCEL,
};

const APP_NAME: &str = "YesirAwake";
const APP_EXE: &str = "YesirAwake.exe";
const DISPLAY_NAME: &str = "Yesir Awake";
const TITLE: &str = "Yesir Awake 卸载";

/// HKCU 下的 Run 键 —— 开机自启项在这里。
const RUN_KEY: &str = "Software\\Microsoft\\Windows\\CurrentVersion\\Run";
/// HKCU 下的 Uninstall 键根路径 —— 我们要清除的是它下面的子键 APP_NAME。
const UNINSTALL_ROOT: &str = "Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall";

// Windows CreateProcess 标志：DETACHED_PROCESS 让子进程脱离父控制台，
// CREATE_NO_WINDOW 保证不会闪一个黑框。两个一起给才能真的静默。
const DETACHED_PROCESS: u32 = 0x00000008;
const CREATE_NO_WINDOW: u32 = 0x08000000;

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

/// 取当前 exe 所在目录。卸载时要拿它做「安装目录」用。
fn current_exe_dir() -> Option<PathBuf> {
    const CAP: usize = 32768;
    let mut buf: Vec<u16> = vec![0u16; CAP];
    let n =
        unsafe { GetModuleFileNameW(std::ptr::null_mut(), buf.as_mut_ptr(), CAP as u32) } as usize;
    if n == 0 || n >= CAP {
        return None;
    }
    let path = String::from_utf16(&buf[..n]).ok()?;
    PathBuf::from(path).parent().map(|p| p.to_path_buf())
}

fn main() {
    let install_dir = match current_exe_dir() {
        Some(d) => d,
        None => {
            msg(
                TITLE,
                "找不到当前 exe 位置，卸载中止。",
                MB_OK | MB_ICONERROR,
            );
            return;
        }
    };

    let confirm = format!(
        "将从下列位置卸载 {}：\n\n{}\n\n继续吗？",
        DISPLAY_NAME,
        install_dir.display()
    );
    if msg(TITLE, &confirm, MB_OKCANCEL | MB_ICONWARNING) != IDOK {
        return;
    }

    // 逐项尽力做，任何一项失败都不中止，最终汇总。
    let mut warnings: Vec<String> = Vec::new();

    // 1) 停掉正在跑的 YesirAwake。taskkill 找不到会返回非零，无所谓。
    let _ = std::process::Command::new("taskkill")
        .args(["/F", "/IM", APP_EXE])
        .output();
    // 短暂等 Windows 释放文件句柄。
    std::thread::sleep(std::time::Duration::from_millis(400));

    // 2) 删开始菜单快捷方式。
    if let Err(e) = remove_start_menu_shortcut() {
        warnings.push(format!("开始菜单快捷方式未清理：{}", e));
    }

    // 3) 清掉 Run 里的自启项。value 不存在时 RegDeleteValueW 返回非 0，忽略。
    unsafe { delete_reg_value(RUN_KEY, APP_NAME) };

    // 4) 清掉 Uninstall\YesirAwake 子键（连同下面所有 value）。
    unsafe { delete_reg_subkey(UNINSTALL_ROOT, APP_NAME) };

    // 5) 派一个 detached cmd.exe 延迟删除安装目录。
    //
    // 为什么要 detach + 延迟：
    // - detach：本进程 exit 后 cmd 仍要继续跑，不能是本进程的子进程；
    // - 延迟：本 exe 现在还在 install_dir 里被打开着，Windows 不让删；
    //         2 秒足够我们退出 + 系统释放句柄。
    if let Err(e) = spawn_delayed_cleanup(&install_dir) {
        warnings.push(format!("安装目录延迟清理任务派发失败：{}", e));
    }

    // 6) 汇报。
    let mut body = format!(
        "{} 已卸载。\n\n安装目录将在几秒内被清理：\n{}",
        DISPLAY_NAME,
        install_dir.display()
    );
    if !warnings.is_empty() {
        body.push_str("\n\n以下项目需要你手动确认：\n");
        for w in &warnings {
            body.push_str("  • ");
            body.push_str(w);
            body.push('\n');
        }
    }
    msg(TITLE, &body, MB_OK | MB_ICONINFORMATION);
}

/// 删除 HKCU 下 `key_path` 里的具名 value。
unsafe fn delete_reg_value(key_path: &str, value_name: &str) {
    let kp = to_wide(key_path);
    let vn = to_wide(value_name);
    let mut hkey: HKEY = std::ptr::null_mut();
    if RegOpenKeyExW(HKEY_CURRENT_USER, kp.as_ptr(), 0, KEY_SET_VALUE, &mut hkey)
        == ERROR_SUCCESS
    {
        RegDeleteValueW(hkey, vn.as_ptr());
        RegCloseKey(hkey);
    }
}

/// 删除 HKCU 下 `parent_path\subkey` 这个整个子键。
///
/// RegDeleteKeyW 会连带删除子键里的所有 value，但不会递归删除子子键 ——
/// 幸好我们的 Uninstall\YesirAwake 是叶子键，没有孙子。
unsafe fn delete_reg_subkey(parent_path: &str, subkey: &str) {
    let pp = to_wide(parent_path);
    let sk = to_wide(subkey);
    let mut hkey: HKEY = std::ptr::null_mut();
    if RegOpenKeyExW(HKEY_CURRENT_USER, pp.as_ptr(), 0, KEY_SET_VALUE, &mut hkey)
        == ERROR_SUCCESS
    {
        RegDeleteKeyW(hkey, sk.as_ptr());
        RegCloseKey(hkey);
    }
}

/// 删掉开始菜单里的 Yesir Awake 快捷方式。
///
/// 快捷方式位置由 [Environment]::GetFolderPath('Programs') 确定，同样用
/// PowerShell 计算，以免和安装器那边的路径口径不一致（考虑到用户可能
/// 重定向了「开始菜单」目录、或 OneDrive 接管等各种奇葩场景）。
fn remove_start_menu_shortcut() -> std::io::Result<()> {
    let script = format!(
        "$p = [Environment]::GetFolderPath('Programs') + '\\{name}.lnk'; \
         if (Test-Path $p) {{ Remove-Item -Force $p }}",
        name = DISPLAY_NAME
    );

    let status = std::process::Command::new("powershell")
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-ExecutionPolicy",
            "Bypass",
            "-Command",
            &script,
        ])
        .status()?;

    if status.success() {
        Ok(())
    } else {
        Err(std::io::Error::new(
            std::io::ErrorKind::Other,
            format!("powershell exited with {:?}", status.code()),
        ))
    }
}

/// 派一个 detached cmd.exe 延迟删除安装目录。
///
/// 命令做的事：
///   1) `timeout /t 2 /nobreak >nul`：等 2 秒，让本 exe 有机会退出、
///      文件句柄被 Windows 释放；
///   2) `rmdir /s /q "<install_dir>"`：递归安静删除目录，包括我们自己
///      这个 uninstaller.exe。
///
/// 「&」而不是「&&」是有意的：即便 timeout 出于某些奇怪原因返回非零，
/// rmdir 也照跑。反正也没别的东西能救场。
fn spawn_delayed_cleanup(install_dir: &Path) -> std::io::Result<()> {
    let dir = install_dir.to_string_lossy().to_string();
    // cmd /c 后面整体作为一个参数传入，Rust 的 CommandExt 会做基本的
    // Windows 命令行拼接。dir 里可能含空格，加双引号包起来。
    let payload = format!(
        "timeout /t 2 /nobreak >nul & rmdir /s /q \"{}\"",
        dir
    );
    std::process::Command::new("cmd")
        .args(["/c", &payload])
        .creation_flags(DETACHED_PROCESS | CREATE_NO_WINDOW)
        .spawn()?;
    Ok(())
}
