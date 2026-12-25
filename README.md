# 星巡 AI 智能运维

**测试版** · [桌面安装包](https://github.com/fredliu168/aiops/releases) · [本机快速上手](#本机快速上手) · [Linux 部署](docs/server.md) · [Windows 远程桌面](docs/windows-desktop.md) · [MCP 接入](docs/mcp.md)

星巡是一套自托管的服务器运维工具。在 Linux 主机上运行 Rust 服务后，可以从电脑或 iPad 查看负载和网络流量、传输文件、管理 Docker 容器、打开交互终端，也可以让 AI 协助诊断。Apple TV 还能把同一服务上的影片目录变成可浏览的片库。

日常操作在客户端完成。服务端通过同一端口提供客户端 API 和 MCP，无需部署 Web 管理页面。

![星巡桌面端并排显示服务器监控、文件管理和编辑器](docs/images/desktop-client.png)

## 选择客户端

| 使用场景 | 平台 | 从这里开始 |
| --- | --- | --- |
| 远程帮助他人操作安卓手机 | Android 8.0 及以上、浏览器 | [星巡手机协助](android_assist/README.md) · 一次性邀请、共享屏幕、圈点指引和经本人授权的代操作 |
| 桌面运维 | macOS、Windows、Linux | [桌面使用指南](desktop_client/README.md) · macOS 和 Windows 可下载安装包，Linux 从源码运行 |
| 听音乐 | macOS 桌面 | [星巡音乐](music_player/README.md) · 独立 Rust 播放器，支持本地文件及 AIOps 工作目录 |
| 随身巡检 | iPadOS 17 及以上 | [星巡运维 iPad 版](ipad_client/README.md) · macOS 风格多窗口、文件预览、终端和只读 AI 诊断 |
| 家庭影院 | tvOS 17 及以上 | [星巡影院](appletv_client/README.md) · 影片扫描、海报、分类和续播 |
| 接入外部 AI 工具 | 支持 MCP Streamable HTTP 的客户端 | [MCP 配置与工具清单](docs/mcp.md) · 使用单独签发的 MCP 访问密钥 |

只想先看界面，可以在 iPad 版连接窗口点「体验离线演示」，无需服务器或密钥。

<details>
<summary>查看 iPad 和 Apple TV 界面</summary>

| iPad · 服务器概览 | Apple TV · 影片库 |
| --- | --- |
| ![iPad 上的负载、资源使用和网络流量](ipad_client/Preview/Overview.png) | ![Apple TV 上按类型展示的影片海报](appletv_client/Preview/Library.png) |

</details>

## Flutter 手机客户端

[星巡运维手机版](mobile_client/README.md)支持 iOS 和 Android，可查看 Linux 主机状态、网卡实时速率和累计流量，左滑启停或删除 Docker 容器，发送单次 Shell 命令、连接交互终端并使用 Playground 只读诊断。进入 `mobile_client` 执行 `flutter pub get` 和 `flutter run`，可先选择「体验离线演示」。

## 本机快速上手

**完整体验请使用 Linux 服务端。** 桌面端连接时会请求主机状态，需要服务端能读取 `/proc` 并运行 `df`。在 macOS 上也可以启动服务验证 API，或用 iPad 模拟器体验文件和终端功能。

以下命令在仓库根目录执行，需要支持 Rust 2024 版的工具链、OpenSSL 和 curl。Linux 构建还需要 C/C++ 编译器，Debian 或 Ubuntu 可安装 `build-essential`。

### 1. 启动临时服务

在第一个终端创建独立的测试目录、示例文件和随机连接密钥，然后启动仅监听本机回环地址的服务。

```sh
(
  set -eu
  umask 077
  demo_dir=$(mktemp -d "${TMPDIR:-/tmp}/xingxun.XXXXXXXX")
  mkdir "$demo_dir/data"
  printf 'Hello, Xingxun!\n' > "$demo_dir/data/welcome.txt"
  openssl rand -hex 32 > "$demo_dir/key"
  printf '连接密钥文件  %s/key\n' "$demo_dir"

  KEY_FILE="$demo_dir/key" \
  FILE_ROOT="$demo_dir/data" \
  BROWSE_HOME="$demo_dir/data" \
  LISTEN=127.0.0.1:8010 \
  cargo run --locked
)
```

看到 `Client API listening on 127.0.0.1:8010` 后，保持这个终端运行。在第二个终端检查服务。

```sh
curl -fsS http://127.0.0.1:8010/health
```

返回 `ok` 表示服务已启动。直接访问根路径 `/` 得到 404 属于正常行为。

### 2. 连接并验证

1. 在 Linux 桌面端的「我的服务器」中点「添加服务器」。使用 Mac 调试时，在同机的 [iPad 模拟器](ipad_client/README.md#启动)中打开星巡运维。
2. 服务器地址填 `http://127.0.0.1:8010`。连接密钥填第一个终端所示文件里的 **64 个十六进制字符**。地址末尾无需添加 `/v1`。
3. 连接后打开「文件管理」，查看 `welcome.txt`。在「终端」执行 `pwd`，应看到刚创建的 `data` 目录。

按 Ctrl+C 停止服务。每次从头运行示例都会生成新的目录和密钥。长期使用请按[部署指南](docs/server.md)配置持久化目录。

## 连接远程服务器

### 两台电脑异地组网（测试版）

在公网服务器运行独立的星巡组网中转，两台电脑各自启动组网进程。在「系统设置 → 异地组网」绑定本机后，可查看直连或中转状态、延迟和流量，复制对端虚拟 IP 或连接 SSH。请先阅读[双机组网与权限说明](docs/lan.md)。

### 桌面端通过 HTTPS 连接远程桌面

1. 在服务器启用 RDP（默认端口 `3389`）或 VNC（默认端口 `5900`），确保星巡服务能通过所在网络命名空间的 `127.0.0.1` 访问该端口。无需向公网开放桌面端口。
2. 通过 HTTPS 登录星巡，打开「设置 → SSH 与端口 → 远程桌面」，选择协议，确认服务器端口。反向代理需支持 `/v1/browser-proxy` 的 WebSocket 升级。
3. RDP 请填写用户名（支持 `域名\用户名`）和密码，VNC 使用桌面服务的 VNC 密码。仅当 VNC 服务无需认证时留空。RDP 证书不受信任时，请向管理员核对 SHA-256 指纹后再选择「仅本次信任」。
4. 点击「连接」后直接在星巡窗口操作远程桌面，顶部可发送 Ctrl + Alt + Del。点击「断开」会关闭会话并释放本机临时端口。星巡不保存桌面密码。

两种协议均内置，无需另装远程桌面程序。每个服务器连接可开启一条临时桌面隧道。本机其他程序也能访问临时端口，请保留桌面服务的登录验证。VNC 支持 RFB 3.3、3.7、3.8 的经典密码认证和无认证模式，使用原始像素传输，高分辨率下带宽占用较大。RDP 支持 TLS 和 NLA，使用星巡地址的主机名校验证书。

### 原生控制 Linux 桌面

在被控电脑已登录的 **X11（Xorg）** 桌面中运行 Linux 服务端。通过 HTTPS 登录星巡，在「设置 → SSH 与端口 → 远程桌面」选择 **Linux**，或从桌面模式的「Apps → 远程桌面」直接连接。无需启用 VNC 或 RDP。

画面优先使用 H.264（OpenH264），无法编解码时回退 JPEG。支持键鼠、滚动、全屏和调整画质。反向代理须允许 `/v1/linux-desktop` 升级为 WebSocket。暂不支持 Wayland，也不会在无图形会话的服务器上创建新桌面。详见 [Linux 原生桌面配置](docs/server.md#原生控制-linux-桌面)。

### 控制 Windows 桌面

在目标电脑已登录的 Windows 桌面中运行 `xingxun-aiops.exe`，通过 HTTPS 反向代理接入。使用新版星巡桌面客户端添加服务器，登录后直接选择 **Windows** 控制当前主屏幕，或选择 **RDP** 连接本机 3389。原生模式无需开启系统远程桌面，支持键鼠、滚动、全屏和调整画面。Windows 版服务端仅提供远程桌面。密钥、证书和运行步骤见 [Windows 部署与使用指南](docs/windows-desktop.md)。

### 原生控制 macOS 桌面

在要控制的 Mac 上直接运行星巡服务端（macOS 14 或更高版本，构建需要 Xcode Command Line Tools 中的 `swiftc`），在客户端「设置 → SSH 与端口 → 远程桌面」选择 **MAC**：

1. 在 Mac 的「系统设置 → 隐私与安全性」中为运行星巡服务的程序开启「屏幕录制」和「辅助功能」。从终端启动时通常是 Terminal 或 iTerm；用 LaunchAgent 运行时是运行服务的程序。授权后重新启动该程序和星巡服务。
2. 通过 HTTPS 连接星巡，打开远程桌面选择 **MAC** 并点击「连接」。服务端用 ScreenCaptureKit 采集主显示器、用 CGEvent 注入键鼠事件，不需要在 Mac 上启用「屏幕共享」、VNC 或 RDP，也无需安装其他远程桌面程序。
3. 未授予辅助功能权限时仍可查看画面，窗口会显示提示。断开后服务端的辅助程序退出并释放按键。连接前可以设置「分辨率」和「刷新率」：分辨率是等比缩放的上限（如 1920 × 1080、1280 × 720 或显示器原始分辨率），刷新率可选 5–144 帧/秒，实际帧率受显示器刷新率、编码性能和网络带宽限制；设置按服务器保存在本机。未指定时使用服务端缺省值，可用 `MAC_DESKTOP_FPS`（默认 `8`）、`MAC_DESKTOP_MAX_WIDTH`（默认 `1440`）、`MAC_DESKTOP_MAX_HEIGHT`（默认不限）和 `MAC_DESKTOP_QUALITY`（默认 `0.62`，仅用于 JPEG 回退）调节。画面优先使用 H.264 硬件编码，客户端或服务端编码器不支持时自动回退 JPEG。

原生模式只采集主显示器，画面优先按 H.264（VideoToolbox）传输，无法编解码时自动回退 JPEG。反向代理需另外放行 `/v1/mac-desktop` 的 WebSocket 升级。方案取舍和协商细节见[远程桌面画面压缩](docs/screen-stream-compression.md)。

### 桌面端通过 HTTPS 映射多个 TCP 端口

使用 HTTPS 连接星巡服务器，在「系统设置 → 端口映射」中点击「添加」，填写名称、本地端口和目标端口，保存后打开对应开关。通过行末的「…」可编辑、创建副本或删除映射，编辑和删除前请先关闭该条映射。例如同时添加以下两条映射。

| 服务器端口 | 本地端口 | 本机访问方式 |
| --- | --- | --- |
| 22 | 51235 | `ssh -p 51235 user@127.0.0.1` |
| 8080 | 51236 | `http://127.0.0.1:51236` |

请将 `user` 换成实际 SSH 用户名。每条映射独占一个本地端口，仅监听本机 IPv4 回环地址。本机其他程序也可访问该端口，请保留目标服务自身的身份验证。启动表示本地监听成功，访问时才会通过 WSS 连接星巡服务所在网络命名空间内的 `127.0.0.1`。使用容器部署时请确认目标服务在容器内可达。反向代理需支持 `/v1/browser-proxy` 的 WebSocket 升级。

关闭设置窗口后映射继续运行。断开服务器连接或退出客户端会停止全部映射，重新连接后可手动启动保存的配置。此功能无需修改 UFW 规则。

### SSH 本地转发

如果服务监听远端的 `127.0.0.1:8010`，在客户端电脑运行下方命令，把 `user@server` 换成实际登录地址。保持隧道打开，客户端填 `http://127.0.0.1:18010`。

```sh
ssh -NT -L 127.0.0.1:18010:127.0.0.1:8010 user@server
```

### HTTPS 反向代理

为服务配置有可信证书的反向代理，客户端填完整地址，例如 `https://ops.example.com/xingxun`。iPad 和 Apple TV 真机上的 `127.0.0.1` 指向设备自身。

[Linux 部署指南](docs/server.md)包含 Docker 启动命令、镜像导入、环境变量、反向代理要求和故障排查。

## 权限与 AI 功能

**只把连接密钥交给可信的运维人员。** 持有者可以用服务进程的系统权限执行命令。`FILE_ROOT` 限定文件工作区，无法隔离 Shell、交互终端或其他系统操作。请使用独立的低权限账号运行服务。

| 凭据 | 用途 | 管理方式 |
| --- | --- | --- |
| 连接密钥 | 桌面、iPad、Apple TV 连接服务器 | 每个实例使用独立的 `KEY_FILE`，更换文件内容后重启服务 |
| 星巡管理员账号 | 登录管理员接口、查看账号操作记录 | [按需初始化](docs/access-policy.md)，会话有效期 1 小时，切换账号不会提升操作系统权限 |
| 模型 API 密钥 | 让 Playground 调用配置的模型 | 在桌面端配置模型。问题和相关诊断数据会发送给所选模型服务 |
| MCP 访问密钥 | 授权外部 AI 客户端调用 `/mcp` | [在桌面端签发和撤销](docs/mcp.md)，可执行命令、写入文件和控制容器 |

## 开发与验证

服务端源码在 [src/](src/)，AI 工作进程在 [playground/](playground/)。各端的构建步骤见[客户端列表](#选择客户端)，安装包和校验文件见[构建与发布说明](docs/desktop-builds.md)。

在 Linux 或 macOS 上安装 Rust 和 Node.js 22.19 或更高版本。Linux 安装 `Xvfb` 后，`cargo test --locked linux_desktop` 会在独立虚拟显示器中验证屏幕采集、关键帧请求和断开时的键鼠释放。未安装时仅跳过虚拟显示器测试。

集成测试会启动临时回环服务。下面用临时目录提供命令补全测试需要的 `Documents` 文件夹，Playground 测试使用本地模拟模型。

```sh
cargo build --locked
cargo test --locked
(
  set -eu
  test_home=$(mktemp -d "${TMPDIR:-/tmp}/xingxun-test.XXXXXXXX")
  mkdir "$test_home/Documents"
  BROWSE_HOME="$test_home" node tests/smoke.mjs
  rmdir "$test_home/Documents" "$test_home"
)
node tests/web-access.mjs
node tests/mcp.mjs
npm --prefix playground ci --omit=dev --ignore-scripts
node tests/playground.mjs
```

历史资料可查阅[最初的需求草案](REQUIREMENTS.md)和[阶段性评审记录](docs/review-2026-12-09.md)。当前支持范围以各端使用指南和实现为准。
