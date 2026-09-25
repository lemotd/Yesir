// Yesir Awake — Windows 版「保持亮屏」
//
// 只做一件事：让屏幕不熄、系统不待机、不进屏保。
// 实现方式：SetThreadExecutionState(ES_CONTINUOUS | ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED)。
//
// 这一次调用等价于 macOS 版的三层恒定：ES_DISPLAY_REQUIRED 会周期性
// 重置显示器空闲计时器，屏保和自动锁屏都无从触发；ES_SYSTEM_REQUIRED
// 阻止系统进入睡眠。因此我们不需要额外的定时器。
//
// UI：一个系统托盘图标，右键菜单里三项 —— 「保持亮屏」（勾选状态即开关）、
// 「开机启动」（勾选即注册到 HKCU\...\Run）和「退出」。左键单击等同于
// 切换「保持亮屏」。

#![windows_subsystem = "windows"]

use std::mem::{size_of, zeroed};
use std::sync::atomic::{AtomicBool, Ordering};

use windows_sys::core::PCWSTR;
use windows_sys::Win32::Foundation::{ERROR_SUCCESS, HWND, LPARAM, LRESULT, POINT, WPARAM};
use windows_sys::Win32::System::LibraryLoader::{GetModuleFileNameW, GetModuleHandleW};
use windows_sys::Win32::System::Power::{
    SetThreadExecutionState, ES_CONTINUOUS, ES_DISPLAY_REQUIRED, ES_SYSTEM_REQUIRED,
};
use windows_sys::Win32::System::Registry::{
    RegCloseKey, RegDeleteValueW, RegOpenKeyExW, RegQueryValueExW, RegSetValueExW, HKEY,
    HKEY_CURRENT_USER, KEY_QUERY_VALUE, KEY_SET_VALUE, REG_SZ,
};
use windows_sys::Win32::UI::Shell::{
    Shell_NotifyIconW, NIF_ICON, NIF_MESSAGE, NIF_TIP, NIM_ADD, NIM_DELETE, NIM_MODIFY,
    NOTIFYICONDATAW,
};
use windows_sys::Win32::UI::WindowsAndMessaging::*;

const WM_TRAYICON: u32 = WM_USER + 1;
const IDM_TOGGLE: u32 = 1001;
const IDM_AUTOSTART: u32 = 1002;
const IDM_QUIT: u32 = 1003;
const TRAY_ID: u32 = 1;

/// 注册表里我们那一项的名字。查询和写入都用这个作 value name。
const AUTOSTART_VALUE_NAME: &str = "YesirAwake";
/// HKCU 下面用户级 Run 键的完整路径。用户级不需要管理员权限，
/// 只在当前账户登录后生效，正合"托盘小工具"的场景。
const AUTOSTART_KEY_PATH: &str = "Software\\Microsoft\\Windows\\CurrentVersion\\Run";

/// 全局状态：当前是否处于「保持亮屏」开启状态。
///
/// 只在 UI 线程读写（Windows 消息循环是单线程的），用 AtomicBool 只是省事，
/// 顺便留出以后加托盘外触发（例如快捷键、CLI 参数）的余地。
static ENABLED: AtomicBool = AtomicBool::new(false);

/// 把 Rust &str 编成以 0 结尾的 UTF-16 缓冲，喂给 Win32 W-系列 API。
fn to_wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

fn main() {
    unsafe {
        let hinstance = GetModuleHandleW(std::ptr::null());

        let class_name = to_wide("YesirAwakeWnd");
        let wc = WNDCLASSW {
            style: 0,
            lpfnWndProc: Some(wnd_proc),
            cbClsExtra: 0,
            cbWndExtra: 0,
            hInstance: hinstance as _,
            hIcon: std::ptr::null_mut(),
            hCursor: std::ptr::null_mut(),
            hbrBackground: std::ptr::null_mut(),
            lpszMenuName: std::ptr::null(),
            lpszClassName: class_name.as_ptr(),
        };
        if RegisterClassW(&wc) == 0 {
            return;
        }

        // 隐藏窗口，仅用于承接托盘消息。位置尺寸都为 0，也不 ShowWindow。
        let window_title = to_wide("Yesir Awake");
        let hwnd = CreateWindowExW(
            0,
            class_name.as_ptr(),
            window_title.as_ptr(),
            WS_OVERLAPPED,
            0,
            0,
            0,
            0,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            hinstance as _,
            std::ptr::null(),
        );
        if hwnd.is_null() {
            return;
        }

        // 添加托盘图标。用 IDI_APPLICATION 这个系统内置图标做占位，
        // 后续要换成自绘或 .ico 资源都很容易，接口不变。
        let mut nid: NOTIFYICONDATAW = zeroed();
        nid.cbSize = size_of::<NOTIFYICONDATAW>() as u32;
        nid.hWnd = hwnd;
        nid.uID = TRAY_ID;
        nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
        nid.uCallbackMessage = WM_TRAYICON;
        nid.hIcon = LoadIconW(std::ptr::null_mut(), IDI_APPLICATION);
        write_tip(&mut nid.szTip, "保持亮屏：关闭 —— 右键或左键单击切换");
        Shell_NotifyIconW(NIM_ADD, &mut nid);

        // 标准 Win32 消息循环。GetMessageW 返回 0 时（收到 WM_QUIT）跳出。
        let mut msg: MSG = zeroed();
        loop {
            let r = GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0);
            if r <= 0 {
                break;
            }
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }

        // 退出时把执行状态还原，别让程序退出后系统仍以为要保持亮屏。
        // 单进程内 SetThreadExecutionState 是线程本地的，进程结束会自动清理，
        // 但显式复位一次更稳妥，也避免调试期间状态残留。
        SetThreadExecutionState(ES_CONTINUOUS);
        Shell_NotifyIconW(NIM_DELETE, &mut nid);
    }
}

/// 把字符串写进 NOTIFYICONDATAW::szTip 那段固定长度 UTF-16 数组，末尾补 0。
fn write_tip(dst: &mut [u16; 128], src: &str) {
    let wide: Vec<u16> = src.encode_utf16().collect();
    let n = wide.len().min(dst.len() - 1);
    dst[..n].copy_from_slice(&wide[..n]);
    dst[n] = 0;
    // 其余字节保持为 0（zeroed() 初始化过）。
    for slot in dst.iter_mut().skip(n + 1) {
        *slot = 0;
    }
}

unsafe extern "system" fn wnd_proc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    match msg {
        WM_TRAYICON => {
            // 托盘回调的鼠标事件在 lParam 的低 16 位。
            let event = (lp as u32) & 0xFFFF;
            match event {
                WM_LBUTTONUP => toggle(hwnd),
                WM_RBUTTONUP => show_menu(hwnd),
                _ => {}
            }
            0
        }
        WM_COMMAND => {
            let id = (wp as u32) & 0xFFFF;
            match id {
                IDM_TOGGLE => toggle(hwnd),
                IDM_AUTOSTART => toggle_autostart(),
                IDM_QUIT => PostQuitMessage(0),
                _ => {}
            }
            0
        }
        WM_DESTROY => {
            PostQuitMessage(0);
            0
        }
        _ => DefWindowProcW(hwnd, msg, wp, lp),
    }
}

/// 切换保持亮屏状态：调 SetThreadExecutionState + 刷新托盘提示。
unsafe fn toggle(hwnd: HWND) {
    let new_state = !ENABLED.load(Ordering::SeqCst);
    ENABLED.store(new_state, Ordering::SeqCst);
    apply_execution_state(new_state);
    update_tray_tip(hwnd, new_state);
}

/// 应用当前执行状态。
///
/// - 开启：ES_CONTINUOUS 让状态持续到显式清除；ES_DISPLAY_REQUIRED 使
///   显示器保持点亮并抑制屏保和空闲锁屏；ES_SYSTEM_REQUIRED 阻止系统
///   进入睡眠。这三位一起给，等价于「显示器 + 系统 + 屏保」三重不睡。
/// - 关闭：仅 ES_CONTINUOUS，等于清除之前设置的显示器/系统请求，让
///   电源策略回归系统默认。
unsafe fn apply_execution_state(on: bool) {
    let flags = if on {
        ES_CONTINUOUS | ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED
    } else {
        ES_CONTINUOUS
    };
    SetThreadExecutionState(flags);
}

unsafe fn update_tray_tip(hwnd: HWND, on: bool) {
    let mut nid: NOTIFYICONDATAW = zeroed();
    nid.cbSize = size_of::<NOTIFYICONDATAW>() as u32;
    nid.hWnd = hwnd;
    nid.uID = TRAY_ID;
    nid.uFlags = NIF_TIP;
    let tip = if on {
        "保持亮屏：开启 —— 屏幕/系统/屏保都不睡"
    } else {
        "保持亮屏：关闭 —— 右键或左键单击切换"
    };
    write_tip(&mut nid.szTip, tip);
    Shell_NotifyIconW(NIM_MODIFY, &mut nid);
}

/// 弹出托盘右键菜单。
///
/// SetForegroundWindow + TrackPopupMenu 是 Win32 老坑：不先把承接窗口
/// 提到前台，菜单弹出后立刻失焦，用户点第一次会关掉菜单而不触发命令。
unsafe fn show_menu(hwnd: HWND) {
    let menu = CreatePopupMenu();
    if menu.is_null() {
        return;
    }

    let toggle_text = to_wide("保持亮屏");
    let autostart_text = to_wide("开机启动");
    let quit_text = to_wide("退出");
    let empty: [u16; 1] = [0];

    let toggle_flag = if ENABLED.load(Ordering::SeqCst) {
        MF_CHECKED
    } else {
        MF_UNCHECKED
    };
    AppendMenuW(
        menu,
        MF_STRING | toggle_flag,
        IDM_TOGGLE as usize,
        toggle_text.as_ptr(),
    );

    // 开机启动状态每次弹菜单前重新查一遍注册表，
    // 用户如果在外部用注册表编辑器改了，这里也能反映出来。
    let autostart_flag = if autostart_is_enabled() {
        MF_CHECKED
    } else {
        MF_UNCHECKED
    };
    AppendMenuW(
        menu,
        MF_STRING | autostart_flag,
        IDM_AUTOSTART as usize,
        autostart_text.as_ptr(),
    );

    AppendMenuW(menu, MF_SEPARATOR, 0, empty.as_ptr() as PCWSTR);
    AppendMenuW(menu, MF_STRING, IDM_QUIT as usize, quit_text.as_ptr());

    let mut pt = POINT { x: 0, y: 0 };
    GetCursorPos(&mut pt);
    SetForegroundWindow(hwnd);
    TrackPopupMenu(
        menu,
        TPM_BOTTOMALIGN | TPM_LEFTALIGN | TPM_RIGHTBUTTON,
        pt.x,
        pt.y,
        0,
        hwnd,
        std::ptr::null(),
    );
    DestroyMenu(menu);
}

// ---------- 开机启动（HKCU\...\Run） ----------

/// 切换开机启动。若当前已启用就删除注册表项，否则写入当前 exe 路径。
///
/// 写入时总是覆盖为「本次运行的 exe 绝对路径」—— 用户把 exe 挪了位置
/// 再点一次这个开关就能刷新，不用手工去改注册表。
unsafe fn toggle_autostart() {
    if autostart_is_enabled() {
        let _ = autostart_disable();
    } else {
        let _ = autostart_enable();
    }
}

/// 查询 HKCU\...\Run\YesirAwake 是否存在。存在即视为「已启用」。
///
/// 我们不校验 value 里的路径是否指向当前 exe：用户可能有意维护多份
/// 副本，只要值在就当启用。真的想切换目标 exe，点一下菜单就会重写。
unsafe fn autostart_is_enabled() -> bool {
    let key_path = to_wide(AUTOSTART_KEY_PATH);
    let value_name = to_wide(AUTOSTART_VALUE_NAME);

    let mut hkey: HKEY = std::ptr::null_mut();
    let rc = RegOpenKeyExW(
        HKEY_CURRENT_USER,
        key_path.as_ptr(),
        0,
        KEY_QUERY_VALUE,
        &mut hkey,
    );
    if rc != ERROR_SUCCESS {
        return false;
    }

    let rc = RegQueryValueExW(
        hkey,
        value_name.as_ptr(),
        std::ptr::null_mut(),
        std::ptr::null_mut(),
        std::ptr::null_mut(),
        std::ptr::null_mut(),
    );
    RegCloseKey(hkey);

    rc == ERROR_SUCCESS
}

/// 写入自启项。value 是当前 exe 的绝对路径，两端加英文双引号以兼容
/// 路径里含空格的情况（Windows 会把注册表 Run 值直接当命令行解析）。
unsafe fn autostart_enable() -> Result<(), ()> {
    let exe_path = current_exe_path().ok_or(())?;
    let quoted = format!("\"{}\"", exe_path);
    let quoted_wide: Vec<u16> = quoted.encode_utf16().chain(std::iter::once(0)).collect();

    let key_path = to_wide(AUTOSTART_KEY_PATH);
    let value_name = to_wide(AUTOSTART_VALUE_NAME);

    let mut hkey: HKEY = std::ptr::null_mut();
    let rc = RegOpenKeyExW(
        HKEY_CURRENT_USER,
        key_path.as_ptr(),
        0,
        KEY_SET_VALUE,
        &mut hkey,
    );
    if rc != ERROR_SUCCESS {
        return Err(());
    }

    // 数据长度以字节计，包含末尾的 0 —— UTF-16 一个码元 2 字节，
    // 用 * size_of::<u16>()。
    let byte_len = (quoted_wide.len() * std::mem::size_of::<u16>()) as u32;
    let rc = RegSetValueExW(
        hkey,
        value_name.as_ptr(),
        0,
        REG_SZ,
        quoted_wide.as_ptr() as *const u8,
        byte_len,
    );
    RegCloseKey(hkey);

    if rc == ERROR_SUCCESS {
        Ok(())
    } else {
        Err(())
    }
}

/// 删除自启项。
unsafe fn autostart_disable() -> Result<(), ()> {
    let key_path = to_wide(AUTOSTART_KEY_PATH);
    let value_name = to_wide(AUTOSTART_VALUE_NAME);

    let mut hkey: HKEY = std::ptr::null_mut();
    let rc = RegOpenKeyExW(
        HKEY_CURRENT_USER,
        key_path.as_ptr(),
        0,
        KEY_SET_VALUE,
        &mut hkey,
    );
    if rc != ERROR_SUCCESS {
        return Err(());
    }
    let rc = RegDeleteValueW(hkey, value_name.as_ptr());
    RegCloseKey(hkey);

    if rc == ERROR_SUCCESS {
        Ok(())
    } else {
        Err(())
    }
}

/// 取当前 exe 的绝对路径，UTF-16 转 String。
///
/// MAX_PATH（260）在长路径生效时不一定够，用 32K 兜底一次，
/// GetModuleFileNameW 返回值等于缓冲区大小说明被截断，那种极端情况
/// 我们也不好办，就当拿不到路径返回 None。
unsafe fn current_exe_path() -> Option<String> {
    const CAP: usize = 32768;
    let mut buf: Vec<u16> = vec![0u16; CAP];
    let n = GetModuleFileNameW(std::ptr::null_mut(), buf.as_mut_ptr(), CAP as u32) as usize;
    if n == 0 || n >= CAP {
        return None;
    }
    String::from_utf16(&buf[..n]).ok()
}
