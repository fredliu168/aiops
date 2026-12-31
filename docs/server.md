# 星巡服务端部署与排障

[返回项目首页](../README.md) · [账号与入口策略](access-policy.md) · [MCP 接入](mcp.md)

在要管理的 Linux 主机上部署一个实例。需要直接操作宿主机目录、进程和软件时，优先用独立服务账号运行 Rust 二进制。要把文件和命令限制在容器环境内时，可选 Docker 并只挂载需要的目录。两种部署方式都可以只监听宿主机回环地址。

## Docker 部署

**按日期发布的 Linux amd64 镜像**可从[发布页](https://github.com/fredliu168/aiops/releases/tag/server-linux-20261231.2)下载。请按[随包使用说明](linux-image.md)导入、启动或回滚。下方命令适用于原有 v1.1 包和本地构建。

### 1. 准备镜像

以下方式任选一种。后续命令在目标 Linux 主机的同一终端执行，`image` 要与实际导入的镜像标签一致。

**导入发布包**。从 [Linux amd64 服务端发布页](https://github.com/fredliu168/aiops/releases/tag/server-v1.1) 取得镜像和同名的 `.sha256` 文件，在下载目录校验并导入。

```sh
sha256sum --check xingxun-aiops-v1.1.tar.gz.sha256 &&
docker load -i xingxun-aiops-v1.1.tar.gz
image=xingxun-aiops:1.1
```

**从源码构建**。在仓库根目录运行构建脚本，需要能下载基础镜像、Rust 依赖、Debian 软件包和 npm 依赖。

```sh
image=xingxun-aiops:local
./deploy/build-image.sh "$image"
```

默认构建当前工作区。只构建已提交代码可加 `CLEAN=1`，指定目标平台可加 `PLATFORM=linux/amd64`。需要离线搬运时，在构建机运行 `docker save "$image" | gzip > xingxun-image.tar.gz`，在目标机运行 `docker load -i xingxun-image.tar.gz`，并设置相同的 `image` 变量。

### 2. 首次初始化

本例针对标准 Linux Docker 环境。镜像以 UID/GID `65532:65532` 运行，需要可写的数据目录和可读的密钥文件。以下命令只用于新实例。若实例目录已存在，`mkdir` 会中止初始化，以免覆盖原密钥。

```sh
instance="$HOME/.local/share/xingxun"
(
  set -eu
  umask 077
  mkdir -p "$(dirname "$instance")"
  mkdir "$instance"
  mkdir "$instance/data"
  openssl rand -hex 32 > "$instance/key"
  sudo chown 65532:65532 "$instance/data" "$instance/key"
)
```

通过受控渠道把 `$instance/key` 的内容交给客户端使用者。更改所有者后，宿主机普通账号通常需要管理员权限才能读取该文件。请保留实例目录，升级时复用原有数据、密钥和配置。

### 3. 启动与检查

```sh
docker run -d --name xingxun-aiops \
  --restart unless-stopped \
  --read-only --cap-drop ALL --security-opt no-new-privileges \
  -p 127.0.0.1:8010:8010 \
  --mount "type=bind,src=$instance/data,dst=/data" \
  --mount "type=bind,src=$instance/key,dst=/run/secrets/api-key,readonly" \
  "$image"

curl -fsS --retry 5 --retry-connrefused http://127.0.0.1:8010/health
```

返回 `ok` 后即可[通过 SSH 转发或 HTTPS 连接](../README.md#连接远程服务器)。镜像内部监听 `0.0.0.0:8010`，上面的端口映射只开放宿主机回环地址。若宿主机 8010 已占用，可改为 `-p 127.0.0.1:18010:8010`，相应调整健康检查、SSH 转发目标和反向代理上游。镜像自带的健康检查固定访问容器内的 8010 端口。

镜像内含 Node.js 22、Playground 依赖、Python 3、iproute2、procps 和 FFmpeg。更新镜像后需要用新镜像重建容器，普通重启仍使用原镜像。发布包与按提交构建的产物区别见[构建说明](desktop-builds.md)。

## 直接运行二进制

在 Linux 上安装支持 Rust 2024 的工具链及 C/C++ 编译器（Debian、Ubuntu 可安装 `build-essential`）。构建时会编译 OpenH264，x86 主机还可安装 `nasm` 启用汇编优化。在仓库根目录以实际服务账号执行。下例使用独立的用户目录，与上面的容器部署二选一。

```sh
cargo build --release --locked
instance="$HOME/.local/share/xingxun"
(
  set -eu
  umask 077
  mkdir -p "$instance/data"
  if [ ! -e "$instance/key" ]; then
    openssl rand -hex 32 > "$instance/key"
  fi
  KEY_FILE="$instance/key" \
  FILE_ROOT="$instance/data" \
  BROWSE_HOME="$instance/data" \
  LISTEN=127.0.0.1:8010 \
  ./target/release/xingxun-aiops
)
```

长期运行时，把上述环境变量和可执行文件的绝对路径交给服务管理器。仓库中的 [deploy/start.sh](../deploy/start.sh) 使用特定机器的主目录、端口和安装布局，复用前先核对这些设置。

### 原生控制 Linux 桌面

1. 在被控电脑登录 **X11（Xorg）**，打开桌面终端。用 `echo "$XDG_SESSION_TYPE $DISPLAY"` 确认会话，例如 `x11 :0`。Wayland 和 XWayland 暂不支持。无桌面的服务器可继续使用已经配置的 RDP 或 VNC。
2. 在这个终端用当前用户按上文启动二进制，保留会话自带的 `DISPLAY` 和 `XAUTHORITY`。默认 Docker 部署没有宿主机桌面权限。服务端只连接本地显示器，不会创建新会话。**持有连接密钥的人可看到并操作当前桌面**，请只向可信人员提供密钥。
3. 按下方[反向代理](#反向代理)配置 HTTPS，允许 `/v1/linux-desktop` 升级到 WebSocket。通过星巡桌面客户端登录，在「设置 → SSH 与端口 → 远程桌面」选择 **Linux**，设置分辨率上限和刷新率后连接。桌面模式可从「Apps → 远程桌面」直接使用上次设置。
4. 客户端显示 X11 默认屏幕的整个桌面，多显示器共用一个根窗口时会一起显示。键盘按物理键位传输，支持鼠标三键、拖动、水平和垂直滚动。单次会话最长 1 小时。退出控制后服务端释放本次按下的键和鼠标按钮。暂不传输音频和文件剪贴板。

启用 XTEST 且客户端与服务端均支持文字粘贴时，可使用「控制中心 → 粘贴本机文字」。服务端通过当前 X11 会话提供 `CLIPBOARD`，无需安装 xclip。每次主动粘贴最多发送 64 KiB 的 UTF-8 纯文本。远端应用和剪贴板管理器可以读取或保留这些文字，服务端不会自动读取远端剪贴板回传本机。

服务端使用 OpenH264 软件编码，编码器或客户端解码器不可用时回退 JPEG。客户端未指定时，`LINUX_DESKTOP_MAX_WIDTH` 默认 `1440`，`LINUX_DESKTOP_MAX_HEIGHT` 默认 `0`（不限），`LINUX_DESKTOP_FPS` 默认 `8`。画面按比例缩小，H.264 最长边不超过 3840 像素，短边不超过 2160，宽高取偶数。实际帧率受 CPU 和带宽限制。

无法连接时，在启动服务端的同一个终端执行 `xdpyinfo` 检查显示器访问权限。需要 24 位真彩色桌面（每像素 32 位，BGRX）。缺少 `XTEST` 扩展时只能查看画面。支持 `DAMAGE` 扩展时，静止画面会暂停采集。

### 在 Windows 上运行远程桌面服务

Windows 构建提供原生桌面控制和本机 RDP 转发。请按 [Windows 部署指南](windows-desktop.md) 在已登录的用户桌面运行。下文的文件工作区、数据库和 Linux 运维功能不适用于该构建。

### 在 macOS 上运行并原生控制系统桌面

要使用客户端的「MAC」远程桌面，需要把星巡服务端直接运行在要控制的 Mac 上（macOS 14 及以上），不能使用 Linux 容器。在 Mac 上安装 Rust 工具链和 Xcode Command Line Tools（提供 `swiftc`），然后在仓库根目录按上文直接运行二进制的方式启动服务。首次构建会用 `swiftc` 编译并内嵌一个原生桌面辅助程序，不需要另外安装桌面客户端或开启「屏幕共享」、VNC、RDP。

在「系统设置 → 隐私与安全性」中，为运行星巡服务的程序开启：

- **屏幕录制**：由 ScreenCaptureKit 采集主显示器画面。
- **辅助功能**：允许 CGEvent 注入鼠标和键盘事件。缺少时仍可查看画面，但操作会被系统忽略。

从终端启动服务时，授权对象通常是 Terminal 或 iTerm；通过 LaunchAgent 启动时则是运行服务的程序。

> macOS 按代码签名识别 TCC 授权。默认的 ad-hoc 签名把权限绑定到每次构建都会变化的 cdhash，重新构建服务端后需要重新授权。构建后运行 `deploy/sign-macos-server.sh target/release/xingxun-aiops` 可以固定 identifier 的 designated requirement；再次构建并用同一脚本签名后，已授权的屏幕录制和辅助功能权限可以继续沿用（首次切换到该签名时仍需重新授权一次）。
授权后需要重新启动该程序和星巡服务，再在客户端选择「远程桌面 → MAC」连接。客户端可在连接前选择分辨率和刷新率（5–144 帧/秒，实际帧率受显示器刷新率、编码性能和网络带宽限制），未指定时使用服务端缺省值：`MAC_DESKTOP_FPS`（默认 `8`）、`MAC_DESKTOP_MAX_WIDTH`（默认 `1440`）、`MAC_DESKTOP_MAX_HEIGHT`（默认不限）和 `MAC_DESKTOP_QUALITY`（默认 `0.62`，仅用于 JPEG 回退）。分辨率为等比缩放的上限，填 `0` 表示不限制；超过显示器原始分辨率的请求会按原始像素输出。画面优先使用 H.264 硬件编码（VideoToolbox），客户端解码器不可用时自动回退 JPEG。原生模式仅采集主显示器；服务端进程退出或断开连接时会结束对应会话并释放已按下的按键。详见[远程桌面画面压缩](screen-stream-compression.md)。

## 配置与持久化

| 环境变量 | 直接运行时的默认值 | 用途 |
| --- | --- | --- |
| `KEY_FILE` | 必填 | 连接密钥文件路径，内容为 32 字节随机密钥编码成的 64 个十六进制字符 |
| `FILE_ROOT` | 必填 | 已存在的工作区目录，容器内为 `/data` |
| `HOME_PREVIEW` | 默认关闭 | 设为 `1` 后，持有连接密钥的客户端可读取 `BROWSE_HOME` 下不超过 128 MiB 的非隐藏普通文件并生成缩略图。支持的音视频可通过只读流式令牌按需读取，每块最多 4 MiB，不受普通预览的大小限制。不跟随符号链接，文件管理的写入范围仍为 `FILE_ROOT`。 |
| `BROWSE_HOME` | 优先用 `HOME`，再回退到 `FILE_ROOT` | 桌面主目录浏览和默认的终端主目录 |
| `TERMINAL_HOME` | 跟随 `BROWSE_HOME` | 交互终端、单次命令和路径补全使用的主目录，切换工作目录后 `$HOME` 和 `~` 仍指向这里。须使用服务端可访问的绝对目录。Docker 中如需使用宿主机的 `/home/user`，请将该目录挂载到容器中的同一路径，并保留敏感子目录的访问限制。 |
| `LISTEN` | `127.0.0.1:8010` | API 和 MCP 共用的监听地址 |
| `PLAYGROUND_DB` | `FILE_ROOT/.api-ssh/playground.sqlite3` | SQLite 数据库，父目录需要可写 |
| `PLAYGROUND_DIR` | 相对工作目录的 `playground` | 包含 `agent.mjs` 和 `models.mjs` 的目录，镜像中为 `/app/playground` |
| `PLAYGROUND_NODE` | `node` | Node.js 可执行文件，默认从服务进程的 `PATH` 查找 |
| `ADMIN_USERNAME` | 未设置 | 可选的星巡管理员账号，配合下方一种密码来源初始化 |
| `ADMIN_PASSWORD_FILE` 或 `ADMIN_PASSWORD` | 未设置 | 密码文件或密码值，二选一，详见[管理员配置](access-policy.md#在服务端配置管理员) |

数据库同时保存账号、MCP 密钥摘要、传输记录、模型配置和会话，以及影院协同的观影档案、播放进度、收藏/稍后观看/观看记录、设备心跳和短期遥控指令；SMB/WebDAV 外部片库的地址、根目录和用户名保存在同一数据库，密码使用服务器密钥派生的密钥加密保存。即使没有开启 AI 或影院协同，也要保证数据库可写。备份时同时保护工作区、连接密钥和数据库，使用 SQLite 一致性备份或先停服。设置了自定义 `PLAYGROUND_DB` 时，记得单独持久化该路径。多设备协同的接口、同步语义和隐私边界见 [影院协同协议](cinema-sync.md)，HDR/音频、字幕、播放诊断与外部片库见 [影音体验文档](cinema-experience.md)。

## 反向代理

远程访问使用 HTTPS，后端保留在回环地址或受限内网。若对外地址是 `https://ops.example.com/xingxun`，客户端填写这个完整前缀，代理转发到后端前去掉 `/xingxun`。用 `https://ops.example.com/xingxun/health` 测试，应直接返回 `ok`。

| 后端路径 | 代理要求 |
| --- | --- |
| `GET /health` | 允许客户端检查在线状态 |
| `POST /v1/challenge`、`POST /v1/call` | 原样转发 JSON 请求与响应 |
| `POST /history/v1/challenge`、`POST /history/v1/call` | 保留历史记录接口 |
| `POST /v1/data` | 保留 `Authorization`、`X-Offset`、`X-Probe`、视频相关请求头和二进制响应 |
| `GET /v1/term`、`GET /v1/browser-proxy`、`GET /v1/mac-desktop`、`GET /v1/linux-desktop`、`GET /v1/windows-desktop` | 透传 WebSocket Upgrade、原始查询参数、Host、Origin 和 Sec-WebSocket-Protocol，允许长连接 |
| `POST /v1/playground` | 关闭代理响应缓冲，让客户端逐段显示回复 |
| `/mcp` | 使用 MCP 时开放，保留认证头，避免把密钥写入日志 |

代理请求体上限至少设为 **8 MiB**。加密调用使用有效期 60 秒的一次性挑战，通过 HKDF 派生请求和响应密钥，用 AES-256-GCM 保护消息。文件接口 `/v1/data` 使用短期 Bearer 票据传输二进制内容，依赖 HTTPS 或受保护的隧道保障传输机密性。应用层协议尚未经过独立安全审查。

## 按需启用功能

### 从桌面端设置 Linux 网络

连接 Linux 服务或 SSH 后，在「系统设置 → Linux 网络」选择已连接的网卡，填写 IPv4 地址及 CIDR 前缀、网关和逗号分隔的 DNS。网关和 DNS 可以留空。此功能要求目标机使用 NetworkManager，并安装 `nmcli`、`busctl` 和 Python 3。服务账号需要 root 权限或能够通过 `sudo -n` 执行网络管理命令。

应用后请在倒计时内确认保存。NetworkManager 会在 120 秒后自动回滚未确认的临时变更。修改连接所用的 IP 可能中断会话。通过星巡 API 直接连接且服务器地址使用该网卡旧 IP 时，确认请求会尝试新 IP，仍需确保新地址可达且 TLS 证书有效。通过 SSH 连接时，请使用不受此次变更影响的管理地址。保存后按需更新客户端保存的服务器地址。

- **主机监控**依赖 Linux 的 `/proc` 和 `df`。桌面端的进程流量还需 `ss`、`ps` 及查看进程的权限。容器默认只能看到自身命名空间。共享宿主机网络和 PID 命名空间会扩大可见范围，也会改变端口映射行为。需要宿主机指标时，优先考虑直接部署。
- **容器管理**依赖服务账号可用的 Docker CLI 和 Docker 守护进程。当前镜像没有预装 Docker CLI，也没有挂载宿主机套接字。授予套接字访问权会扩大服务账号的主机控制能力。
- **远程解压**需要 Python 3。**视频转码**需要带有 libx264 和 AAC 编码器的 FFmpeg，MKV 还需 ffprobe。更新这些程序后重启服务。
- **Playground** 需要 Node.js 22.19 或更高版本。直接部署时在仓库根目录运行 `npm --prefix playground ci --omit=dev --ignore-scripts`，在桌面端 Playground 的「模型配置」中设置端点、模型和 API 密钥。工作进程由 Rust 服务启动，不单独监听端口。
- **SMB / WebDAV 外部片库**通过星巡服务端访问远程共享，因此服务进程需要能访问对应的 SMB（默认 TCP 445）或 WebDAV（HTTP/HTTPS）地址。WebDAV 目前支持 Basic 认证或无认证，HTTPS 使用内置公共根证书（暂不支持私有 CA）；密码加密依赖当前服务器连接密钥，更换密钥后需要在片库设置中重新保存密码。外部片库暂无服务端 HLS 转码。
- **外部 AI 客户端**使用 [MCP](mcp.md)。它与 Playground 分开配置。MCP 工具可执行命令和写操作，应限制密钥的分发范围与有效期。

## 常见问题

| 现象 | 优先检查 |
| --- | --- |
| 启动即退出 | 查看启动终端或 `docker logs xingxun-aiops`。核对密钥格式、目录是否存在、数据库目录写权限和端口占用 |
| `/health` 正常，桌面端连接失败 | 核对密钥和地址前缀。桌面端会调用 `serverstatus`，需要服务进程能读取 Linux 的 `/proc` 并执行 `df` |
| 能列目录，传文件报 401 或 413 | 检查 `/v1/data` 的认证头、票据是否过期和代理请求体上限。上传和下载每块最多 4 MiB，代理无需容纳整个文件 |
| 桌面端上传超过 10 GiB 的文件失败 | 同时更新桌面端和服务端，检查目标磁盘空间。若单独部署了 `deploy/history.py`，也要更新该脚本。普通下载和 Docker 镜像导入上限仍为 10 GiB |
| 能执行单次命令，交互终端连不上 | 检查 `/v1/term` 的 Upgrade 与查询参数。终端票据 60 秒内有效且只能使用一次，同时最多 4 个交互会话 |
| AI 没有逐字返回，或提示工作进程错误 | 检查代理响应缓冲、服务进程看到的 Node.js 版本、依赖目录和模型配置 |
| 能播放 MP4，无法播放 MKV | 核对客户端平台、服务端版本、ffprobe 和 FFmpeg 编码器。macOS 桌面端和 Apple TV 端支持 MKV 按需转码 |
