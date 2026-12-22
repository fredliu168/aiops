# macOS / Windows 自动构建与发布

推送 `main` 或 `codex/image-browser`、推送 `v*` 标签或在 GitHub Actions 手动执行 **Desktop builds and releases**，
会分别在 macOS 与 Windows runner 运行客户端测试并构建 Release。
Pull Request 也执行相同检查。Flutter 固定为已在本机验证的 3.50.2，升级时应一并验证依赖锁文件。

推送 `main`（或在 `main` 手动执行工作流）后，只有两个平台的测试、构建与打包全部成功，才会自动发布 [GitHub Release](https://github.com/fredliu168/aiops/releases)。`codex/image-browser`、PR 与 `v*` 标签触发的构建仅保存 Artifacts。

在 `codex/image-browser` 上修改服务端代码、依赖、Docker 构建文件或服务端工作流时，[Linux 镜像工作流](https://github.com/fredliu168/aiops/actions/workflows/server-image.yml) 也会构建同一提交。下载对应提交的 `xingxun-server-linux-amd64-<SHA>` 产物并解压，校验 SHA-256 后可用 `docker load -i xingxun-aiops-linux-amd64.tar.gz` 导入镜像。镜像标签是完整提交 SHA。只有 `v1.1` 分支的构建会更新 `server-v1.1` 发布资产。

每次自动发布使用唯一标签 `desktop-main-<运行编号>-<提交短 SHA>`，指向本次实际构建提交，并设置为 Latest。发布资产先写入草稿，全部上传成功后再公开；重新运行同一次构建会补全草稿，已公开版本保持不变。仅发布任务获得 `contents: write`，构建任务维持只读权限。

打开仓库 **Releases → Latest** 下载；也可从 **Actions → Desktop builds and releases → 对应运行 → Artifacts** 下载：

| 平台 | 安装包 | 架构 |
| --- | --- | --- |
| macOS | `xingxun-desktop-macos-universal.dmg` | arm64 + x86_64，包括 M 系列 Mac |
| Windows | `xingxun-desktop-windows-x64.zip` | x64 |

产物包含 SHA-256 文件，发布前再次检查摘要。Actions Artifacts 保留 14 天；Release 资产不受该 14 天保留期影响。macOS DMG 保留 framework 链接和执行权限；
Windows ZIP 包含 EXE、Flutter DLL、插件 DLL、Visual C++ 运行库及 data 目录，须完整解压。
Windows ARM64 原生构建尚未配置。

### Windows 桌面服务端

[Windows desktop server 工作流](../.github/workflows/windows-desktop.yml) 在 Windows x64 上独立运行 Rust 测试、构建和启动检查。下载 Actions 产物 `xingxun-server-windows-x64-<SHA>`，解压后按 [Windows 远程桌面指南](windows-desktop.md) 配置。包内含 `xingxun-aiops.exe`、校验文件、Caddy 配置和指南。Caddy 程序需另行下载，也可使用已有的 HTTPS 代理。

### Windows 客户端

完整解压 ZIP，运行 `xingxun_desktop.exe`。从源码启动时，安装 Flutter 和 Visual Studio 的「使用 C++ 的桌面开发」工作负载后，双击仓库根目录的 `start-pc-client.bat`。

Windows 完整包附带 `lan` 目录。若要使用虚拟 IP，按[异地组网指南](lan.md#windows-x64-客户端)安装节点服务。单独使用组网功能时也可以从 [Windows LAN client 工作流](../.github/workflows/windows-lan.yml)下载独立 ZIP。工作流使用一次性 Windows 环境和临时配对，验证服务安装、网卡地址及路由、配置权限、控制码通信、重启和卸载。

- 在「我的服务器」中粘贴完整 URL，例如 `https://example.com:9100/your-path`。启动时检查在线状态无需读取密钥，连接或编辑时才读取已保存的密钥。
- 标题栏显示本机时间。点击菜单栏右侧的滑杆图标，可选择内置壁纸、导入本地图片或切换深浅色。外观偏好保存在本机。
- 从 Dock 打开「系统配置 → MCP 接入」，可复制带路径前缀的地址、JSON 配置和 PowerShell 命令。详见 [MCP 使用说明](mcp.md)。

### Windows 文件管理

连接服务器后，从 Dock 打开「文件管理」。左侧「个人收藏」提供全部文件、本地文件和传输记录的入口，「位置」显示服务器目录树。右上角可切换列表与网格，拉宽窗口能看到可排序的详情列。点击标题栏的蓝色文件夹可以再开一个窗口。

- 按住 `Ctrl` 点击或框选以追加选择，按住 `Shift` 连选，`Ctrl+A` 全选。按 `F2` 重命名单个选中项，`Esc` 取消。
- `Ctrl+L` 输入远程路径，`Tab` 补全目录，`Ctrl+F` 查找文件，`Alt+↑` 返回上一级，`F5` 刷新当前目录。远程路径使用 `/`。
- 在可写目录中，点右下角「…」上传文件或文件夹。也可在 Windows 文件资源管理器复制文件，再回到文件列表按 `Ctrl+V` 上传。选中远程文件后按 `Ctrl+C`，等复制完成的提示出现后，在本机文件资源管理器中粘贴。

### 平台限制

macOS 产物目前使用临时签名，尚无 Developer ID 公证；Windows 尚未配置代码签名。
工作流不包含服务端管理密钥，也不自动连接、更新生产服务器。
内置浏览器在 macOS 14 及以上使用 WKWebView，在 Windows 使用 WebView2。运行时要求与代理设置见[桌面客户端使用指南](../desktop_client/README.md#内置浏览器)。

本机构建和 macOS 启动问题见 [macOS 分发说明](../desktop_client/MACOS_DISTRIBUTION.md)。
