# macOS 分发

先构建 Universal Release，再制作 DMG：

```sh
cd desktop_client
flutter build macos --release --no-pub
python3 tools/package_macos.py --adhoc-sign
```

输出为 `dist/xingxun-desktop-macos-universal.dmg` 和对应的 `.sha256`。
脚本验证主程序与所有 Mach-O 库均包含 arm64、x86_64，验证应用签名完整性，
通过 `ditto` 保留执行权限和 framework 符号链接，然后检查磁盘映像。
`--adhoc-sign` 在打包副本中从内到外刷新临时签名，修复 Flutter 增量构建后
App.framework 已更新而外层签名未更新的情况；仅接受原本采用临时签名的构建，
不会将 Developer ID 签名降级为临时签名。正式签名产物应不带此参数打包。
请传输 DMG，在目标 Mac 上打开并拖入 Applications，避免直接传输应用包内部文件。

目前应用使用 ad-hoc 临时签名，尚未经过 Apple 公证，完整性校验成功不等于
Gatekeeper 认可。正式公开分发需要 Developer ID Application 证书和 Apple 公证；
Apple Development 证书不能替代它们。M4 已支持 arm64，不需要安装 Rosetta。
当前依赖的最低系统版本为 macOS 13，内置浏览器要求 macOS 14。

若另一台 Mac 仍提示无法打开，请记录完整弹窗、macOS 版本、传输方式，并在该机执行：

```sh
codesign --verify --deep --strict --verbose=2 /Applications/xingxun_desktop.app
spctl --assess --type execute --verbose=4 /Applications/xingxun_desktop.app
ls -l /Applications/xingxun_desktop.app/Contents/MacOS/xingxun_desktop
```

这三项分别检查传输完整性、系统信任判断与执行权限。
开发者未验证的提示按 [Apple 官方说明](https://support.apple.com/102445)处理。
