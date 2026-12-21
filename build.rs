//! Compile the small macOS ScreenCaptureKit/CGEvent helper used by the native
//! Mac desktop endpoint. Other targets do not build or embed it.

use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=src/mac_desktop_helper.swift");

    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }

    let arch = match env::var("CARGO_CFG_TARGET_ARCH")
        .unwrap_or_default()
        .as_str()
    {
        "aarch64" => "arm64",
        "x86_64" => "x86_64",
        other => panic!("原生 Mac 桌面尚不支持此架构：{other}"),
    };
    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR is set by Cargo"));
    let helper = out_dir.join("xingxun-mac-desktop");
    let target = format!("{arch}-apple-macos14.0");
    let status = Command::new("swiftc")
        .args([
            "-O",
            "-swift-version",
            "5",
            "-target",
            &target,
            "src/mac_desktop_helper.swift",
            "-o",
        ])
        .arg(&helper)
        .status()
        .unwrap_or_else(|error| {
            panic!("编译原生 Mac 桌面辅助程序需要 Xcode Command Line Tools 中的 swiftc：{error}")
        });
    assert!(
        status.success(),
        "swiftc 编译 src/mac_desktop_helper.swift 失败"
    );
    println!(
        "cargo:rustc-env=XINGXUN_MAC_DESKTOP_HELPER={}",
        helper.display()
    );
}
