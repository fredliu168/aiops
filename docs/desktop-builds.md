# macOS / Windows 自动构建

推送 `main`、推送 `v*` 标签或在 GitHub Actions 手动执行 **Desktop builds**，
会分别在 macOS 与 Windows runner 运行客户端测试并构建 Release。
Pull Request 也执行相同检查。Flutter 固定为已在本机验证的 3.50.2，升级时应一并验证依赖锁文件。

打开仓库 **Actions → Desktop builds → 对应运行 → Artifacts** 下载：

| 平台 | 安装包 | 架构 |
| --- | --- | --- |
| macOS | `xingxun-desktop-macos-universal.dmg` | arm64 + x86_64，包括 M 系列 Mac |
| Windows | `xingxun-desktop-windows-x64.zip` | x64 |

产物包含 SHA-256 文件，保留 14 天。macOS DMG 保留 framework 链接和执行权限；
Windows ZIP 包含 EXE、Flutter DLL、插件 DLL、Visual C++ 运行库及 data 目录，须完整解压。
Windows ARM64 原生构建尚未配置。

macOS 产物目前使用临时签名，尚无 Developer ID 公证；Windows 尚未配置代码签名。
工作流不包含服务端管理密钥，也不自动连接、更新生产服务器。
内置网页浏览器当前采用 macOS WKWebView，Windows 对应原生浏览器支持尚需开发。

本机构建和 macOS 启动问题见 [macOS 分发说明](../desktop_client/MACOS_DISTRIBUTION.md)。
