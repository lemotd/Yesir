// build.rs —— 只在启用 installer feature 时干活：
// 把两个 payload（YesirAwake.exe 和 YesirUninstaller.exe）拷到 OUT_DIR，
// 让 YesirInstaller.rs 用 include_bytes! 嵌入。
//
// 为什么要 build.rs 中转，而不是直接 include_bytes!(env!("YESIR_PAYLOAD"))：
// rustc 生成 dep-info（.d 文件）时会在 include_bytes! 的路径末尾追加一个
// 转义空格 `\ `，cargo 解析时把这个 `\` 当成行继续符，抛
// 「malformed dep-info format, trailing \」。用 build.rs 拷到 OUT_DIR 后
// include_bytes! 走字面量路径，避开这条触发路径。

use std::path::PathBuf;

fn main() {
    if std::env::var_os("CARGO_FEATURE_INSTALLER").is_none() {
        return;
    }

    // 两个环境变量都要 rerun 感知，任一变了就重编。
    println!("cargo:rerun-if-env-changed=YESIR_PAYLOAD");
    println!("cargo:rerun-if-env-changed=YESIR_UNINSTALLER_PAYLOAD");

    let out_dir = PathBuf::from(std::env::var_os("OUT_DIR").expect("OUT_DIR 未设置"));

    copy_payload("YESIR_PAYLOAD", &out_dir.join("payload.bin"));
    copy_payload("YESIR_UNINSTALLER_PAYLOAD", &out_dir.join("uninstaller.bin"));
}

fn copy_payload(env_var: &str, dst: &std::path::Path) {
    let src = match std::env::var_os(env_var) {
        Some(v) => PathBuf::from(v),
        None => panic!(
            "构建 YesirInstaller 需要 {} 环境变量指向对应 exe。\n\
             用 pack.ps1 打包会自动设置这个变量。",
            env_var
        ),
    };
    if !src.exists() {
        panic!("{} 指向的文件不存在：{}", env_var, src.display());
    }
    std::fs::copy(&src, dst).unwrap_or_else(|e| {
        panic!("拷贝 payload 失败: {} -> {}: {}", src.display(), dst.display(), e)
    });
    println!("cargo:rerun-if-changed={}", src.display());
}
