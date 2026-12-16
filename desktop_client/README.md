# 星巡运维 · 桌面客户端

[返回项目首页](../README.md) · [安装包与校验文件](https://github.com/fredliu168/aiops/releases) · [构建与发布](../docs/desktop-builds.md) · [服务端部署](../docs/server.md)

Flutter 桌面端直接连接星巡服务。可以在同一桌面上并排打开监控、文件管理、终端和 Playground，边排查问题边查看指标。客户端电脑无需安装 Node.js。

![桌面端同时打开终端、Playground 和系统配置](../docs/images/desktop-terminal-playground-system.png)

## 安装与连接

| 平台 | 安装方式 | 从源码启动 |
| --- | --- | --- |
| macOS | 打开 Universal DMG，把应用拖到「应用程序」。临时签名与启动问题见 [macOS 分发说明](MACOS_DISTRIBUTION.md) | 双击 [start-pc-client.command](../start-pc-client.command) |
| Windows x64 | 完整解压 ZIP，保留 DLL 和 data 目录，运行 `xingxun_desktop.exe` | 双击 [start-pc-client.bat](../start-pc-client.bat) |
| Linux | 使用 Flutter Linux 桌面工具链 | 在仓库根目录运行 [./start-pc-client.sh](../start-pc-client.sh) |

从源码启动需要 Flutter SDK 和对应平台的构建工具。Windows 还需安装 Visual Studio 的「使用 C++ 的桌面开发」工作负载并把 [NuGet CLI](https://www.nuget.org/downloads) 加入 PATH。

1. 在「我的服务器」中点「添加服务器」，填写名称、服务器 URL 和连接密钥。连接时会查询 Linux 主机状态，服务端需能读取 `/proc` 并运行 `df`。
2. 远程地址可以带端口和路径前缀，例如 `https://ops.example.com:9443/xingxun`。私有 CA 可在服务器配置中选择 PEM 根证书。通过 [SSH 本地转发](../README.md#连接远程服务器)时可以使用回环 HTTP 地址。
3. 将服务端 `KEY_FILE` 中的 64 个十六进制字符填入「连接密钥」，保存服务器并点击连接。服务器清单保存在本机，密钥默认只在本次运行期间保留，也可以勾选「在本机安全存储中保存密钥」。
4. 需要星巡管理员功能时，点左上角星巡图标或顶栏账号切换身份。账号初始化、登录和注销见[访问策略](../docs/access-policy.md)。

## 窗口与常用操作

桌面模式下可拖动标题栏移动窗口、拖动边缘调整大小。点击桌面空白处最小化所有窗口，点 Dock 图标恢复。拖动 Dock 图标可以调整顺序，右键菜单可隐藏或退出工具。

在「显示」菜单切换深浅色，或右键点击桌面更换壁纸。自选图片会复制到应用目录，重启后继续使用。选择「恢复默认壁纸」可换回金门大桥照片。

### 文件管理

| 操作 | 用法 |
| --- | --- |
| 打开与排序 | 双击或按回车打开。点列表列头按名称、大小、权限或修改时间排序，再点一次反向排序 |
| 选择与改名 | 在空白处拖动框选。单击选中后再次单击同一行进入重命名，回车提交，Esc 取消 |
| 本地与远程互传 | 点「本地文件」选择本地目录，上传到当前远程目录，或把远程选中文件下载到这里 |
| 粘贴上传 | 在系统文件管理器复制文件或文件夹，在客户端文件列表按 ⌘V 或 Ctrl+V |
| 拖动 | 在 macOS 桌面模式中，拖到远程目录行或另一个文件窗口可以移动文件，拖出窗口可下载到本机。右键列表空白处设置「拖放下载目录」 |
| 图片预览 | 选中图片后按空格打开，左右方向键切换，空格或 Esc 关闭 |
| 文本与表格 | 使用 ⌘S 或 Ctrl+S 保存。标题后的星号表示有未保存的修改。表格支持 `.xlsx` 和 `.xlsm`，编辑单元格后回车写入并下移 |
| 解压 | 打开压缩包或选「解压到…」，确认目标目录后在服务器后台执行，可查看进度 |

普通上传与下载每个文件最多 10 GiB，每块最多 4 MiB。同名上传会失败。分页接口每页最多 100 项，旧的非分页列表接口最多返回 4096 项。文本与表格编辑上限为 4 MiB，旧式 `.xls` 可先另存为 `.xlsx`。

解压需要服务器提供 Python 3。支持 ZIP、TAR、Gzip、Bzip2、XZ 及常见的压缩 TAR 变体，单次最多写出 4 GiB。默认不覆盖同名文件，跳过软链接、硬链接和设备文件，拒绝越过目标目录的路径。

### 图片和音视频

- **图片浏览**支持 PNG、JPG/JPEG、GIF、WebP、BMP 和 WBMP，单张上限 128 MiB。文件列表和图库复用服务端生成的缩略图。旧服务端不支持缩略图时，仅对不超过 16 MiB 的原图尝试本地生成。连续 20 秒无进展可重试。
- **大图和幻灯片**支持双击缩放、拖动平移、方向键切换。幻灯片从当前图片开始循环，空格暂停或继续，Esc 退出。播放间隔可选 2、3、5 或 10 秒。
- **macOS 音视频**在远程工作区双击即可播放。MP4、MOV、M4V 默认按需读取原画，可切换清晰度。带「本机」标记的选项仅调整本机输出分辨率，仍传输原画。播放超过 10 GiB 的影片需要支持流式传输的客户端和服务端。
- **MKV** 需要服务端通过 FFmpeg 和 ffprobe 生成 HLS 分段，默认选择不高于 480p 的档位。服务端按需生成 4 秒分段，最多并行转码两段。若高分辨率视频反复缓冲，可先降低清晰度并检查服务端转码负载。

### 监控、终端与 AI

- **系统负载**每 5 秒采样，展示 1、5、15 分钟负载及趋势。内存、磁盘和负载指标取自运行服务的系统环境。
- **网络传输**的网卡汇总来自 `/proc/net/dev`。进程表使用 `ss` 和 `ps` 采样活动 TCP 连接，从本次打开概览开始累计，连接关闭后相应计数停止增长。统计范围和时间不同，两组数值可能不同。容器隔离也会影响可见进程。
- **单次命令**由服务进程在服务器上执行 `/bin/sh -c`，初始目录为 `BROWSE_HOME`，后续命令保留切换后的工作目录。执行上限 30 秒，标准输出和标准错误各保留最多 1 MiB。运行 vim、less 或 htop 等程序时请用「连接终端」打开独立的交互式 PTY。
- **Docker** 需要服务进程有权调用 Docker CLI。先核对服务器和容器标识，再执行启停或删除。命令超时后请先刷新状态。
- **Nginx 配置**从工作区下的 `etc/nginx`、`etc/nginx/conf.d` 和 `etc/nginx/sites-available` 读取文件。使用「检查并重载」前，先确认编辑的目录对应目标 Nginx 实例实际加载的配置。SSH 服务与监听端口可在「系统配置 → SSH 与端口」查看。
- **Playground** 在「模型配置」中设置模型服务，桌面诊断可读取主机状态和预设报告。启用外部 AI 客户端时，在「系统设置 → AI 访问密钥（MCP）」签发密钥，再到「系统配置 → MCP 接入」复制地址和配置。详见 [MCP 文档](../docs/mcp.md)。

### 内置浏览器

![桌面内置浏览器在本机渲染，通过选定服务器访问网页](../docs/images/desktop-browser.png)

从 Dock 或侧栏打开「浏览器」，输入网址或搜索词。页面由本机浏览器渲染，网络请求通过 `/v1/browser-proxy` 发往选定服务器。客户端不修改系统代理。访问 `http://127.0.0.1:8080` 时，目标是服务器上的 8080 端口。

| 平台 | 渲染与网络 | 注意事项 |
| --- | --- | --- |
| macOS 14 及以上 | WKWebView 与 SOCKS5 代理 | 访问回环服务时会建立本机端口映射。端口被占用时请先检查本机监听程序 |
| Windows | Microsoft Edge WebView2 与本地 HTTP 代理，HTTPS 通过 CONNECT 转发 | 缺少运行时可安装 [Evergreen WebView2 Runtime](https://developer.microsoft.com/microsoft-edge/webview2/#download-section)，再点「重试」 |

每个窗口使用独立的代理环境，窗口内的标签页共享该环境。新建标签页、关闭标签页、定位地址栏分别使用 ⌘T、⌘W、⌘L，Windows 使用 Ctrl 替代 ⌘。若浏览器和终端同时连接失败，检查[反向代理的 WebSocket 配置](../docs/server.md#反向代理)。

## 开发与验证

在本目录执行以下命令。CI 使用的工具链和打包步骤见[桌面构建与发布](../docs/desktop-builds.md)。

```sh
flutter pub get --enforce-lockfile
flutter test --no-pub
python3 tools/extract_archive_selftest.py
```

- 修改[远程解压脚本](tools/extract_archive.py)后，在本目录运行 `python3 tools/embed_extract_script.py` 同步客户端内嵌版本。
- 为避开 Flutter 3.50 在 macOS 无障碍桥上更新可选文本时出现的崩溃，动态命令输出和状态提示沿用普通 `Text` 加复制按钮。静态内容仍可使用可选文本。
- 桌面图标的作者与出处见[图标来源清单](assets/macos-icons/sources.json)。
