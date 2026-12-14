# 星巡AI智能运维 测试版本

Rust 服务内置中文网页，管理员可浏览一个配置好的文件目录，上传新文件及下载已有文件。每个文件上限 1 TiB，每块最多 4 MiB，单个目录最多列出 4096 项。文件写入成功后才以目标名称发布，同名上传会失败。每个服务实例使用独立的管理密钥。完整产品范围见 [REQUIREMENTS.md](REQUIREMENTS.md)。

客户端管理员宿主机上传采用 512 KiB 分块，上限 1 TiB；开始前重新认证并授权目标路径、文件大小和 SHA-256，完整校验后发布文件。普通模式沿用断点续传；管理员模式中断后需重新授权并从头上传，暂不支持目录上传。

## 本机运行

### 容器连接宿主机终端

在宿主机以实际运维账号执行 `sh deploy/enable-host-terminal.sh <容器可访问的宿主机地址>`。脚本自动获取当前账号和主目录，生成独立 SSH 密钥并固定本机 SSH 主机公钥，不绑定特定用户名。容器需要挂载该账号的主目录，设置 `BROWSE_HOME` 指向该目录，并安装 SSH 客户端；重连 Terminal 后以该宿主机账号的权限执行命令。未配置时仍使用容器终端。也可用 `TERMINAL_SHELL` 显式指定终端启动器。切换应用管理员身份不会自动将终端提升为 root，终端提权沿用宿主机 sudo 规则。

终端选中文字后使用 Ctrl+Shift+C（macOS 为 Cmd+C）复制，Ctrl+Shift+V / Cmd+V 粘贴，或使用右键菜单；Ctrl+C 保留为中断命令。

需要 Rust 工具链。以下命令从项目根目录执行，创建独立测试目录与密钥文件。

```sh
demo_dir=$(mktemp -d)
mkdir "$demo_dir/data"
(umask 077 && openssl rand -hex 32 > "$demo_dir/key")
KEY_FILE="$demo_dir/key" FILE_ROOT="$demo_dir/data" ADMIN_USERNAME=admin ADMIN_PASSWORD='replace-with-a-long-random-password' cargo run --locked --release
```

首次部署时设置 `ADMIN_USERNAME` 和 `ADMIN_PASSWORD` 引导系统管理员账号；两项必须同时设置，密码至少 12 位。打开 http://localhost:8011/account 登录管理员账号，在系统管理区手动创建普通用户。用户不能自行注册。账号密码用 Argon2 哈希保存，浏览器账号会话使用 HttpOnly Cookie。服务默认监听回环地址。

## 多主机管理

普通用户在 `/account` 登录后可管理自己的服务器清单，分别填写名称、服务器 IP / 域名、服务端口（默认 `8010`）和目标服务的 64 位十六进制密钥。主机资料按用户 ID 隔离；密钥使用服务端主密钥加密后保存在 SQLite。远程管理入口使用 HTTPS 并提供浏览器信任的证书；本机 SSH 隧道入口使用 HTTP，例如在客户端填写 `localhost` 和端口 `18113`，对应转发地址 `http://127.0.0.1:18113`。

点击服务器卡片会在独立标签页打开所选主机的管理界面，各目标需部署支持多主机登录的版本。系统管理员可以在账号中心查看全部用户，以及用户新增、修改、删除主机配置的审计记录。审计记录不包含密钥，也不记录远程服务器内的 Shell 命令或其他运维操作。

## Flutter Desktop 本地客户端

![macOS 桌面模式：文件管理、服务器监控和多窗体编辑](docs/images/desktop-client.png)

桌面模式支持多个窗体同时显示，可拖动移动、调整大小，并通过 Dock 切换文件管理、监控、Terminal 和编辑器。

![桌面多窗体：Terminal、Playground 和系统配置](docs/images/desktop-terminal-playground-system.png)

Terminal、Playground 和系统配置可并排使用，便于执行服务器命令、查看 AI 运维结果，以及管理 SSH 服务和监听端口。

![桌面内置浏览器：本地渲染网页，通过服务器出口访问](docs/images/desktop-browser.png)

内置浏览器在客户端本地渲染网页，通过当前服务器的 IP、协议和端口建立加密转发通道；支持网址搜索、前进后退、网页标题同步，以及选中文字后复制到本机剪贴板。

客户端使用 Flutter Desktop 构建为本机窗口应用，不需要打开服务器上部署的网页，也不需要在本机运行 Node.js。需要安装 Flutter SDK 和对应平台的桌面构建工具。macOS 双击 `start-pc-client.command`，Windows 双击 `start-pc-client.bat`，Linux 执行 `./start-pc-client.sh`；首次启动会生成 Flutter 桌面平台工程。

客户端包含本机服务器清单、服务器状态概览、文件管理、Shell 和 Docker 管理。服务器资料保存在本机；连接密钥默认仅在应用运行期间保留，勾选后通过系统安全存储保存。HTTPS 使用操作系统信任的证书链；自签名或私有 CA 可在服务器配置中选择 PEM 根证书，TLS 证书验证始终开启。SSH 本地转发可使用 HTTP，并限制为本机地址。管理界面和加密 API 请求均由 Flutter 客户端直接完成。

已知问题：Flutter 3.50（含当前最新的 3.50.2）在 macOS 上有无障碍桥回归——只要本机有 AX 客户端附着（VoiceOver、输入法如微信输入法、窗口或剪贴板工具等），并且文本类语义节点的值发生变化，引擎就会向 AXPlatformNodeCocoa 发送它没有实现的 `startEditing`，进程以 `unrecognized selector` 直接 abort（见 flutter/flutter#196761、#197134，修复 PR #196583 尚未进入 stable）。客户端已把运行中会变化的文本（容器与镜像的操作结果、Shell 单次命令输出、负载/网络卡片的提示行等）从 `SelectableText` 换成普通 `Text` 加「复制」按钮，静态文本（路径、错误详情、统计口径）仍可选中复制；新增代码请沿用这条约定。

`.xlsx` / `.xlsm` 表格可以直接在客户端打开：按回车（或行菜单「编辑表格」）进入表格窗口，显示全部工作表、列标题和行号，选中单元格后在顶部输入框改内容（回车写回并下移一行），⌘S / Ctrl+S 保存回服务器；有未保存修改时标题后带星号。保存只重写改动过的单元格，工作表里的样式、行高、列宽、合并单元格和其它部件（workbook、sharedStrings 等）原样写回，不会因编辑丢格式；文件上限 4 MiB，旧版 `.xls` 需要先另存为 `.xlsx`。

PDF 文件可在文件管理中双击或按回车，用客户端内置阅读窗口打开，支持滚动阅读、上一页/下一页、缩放、文字选择复制和加密文档密码输入。普通用户与管理员模式均使用现有认证文件通道；单个 PDF 上限 128 MiB，超过上限可下载到本地阅读。

视频文件可双击或按回车在内置播放器中打开，支持播放/暂停、进度定位、音量和全屏。识别 MP4、MKV、MOV、AVI、WebM、M4V、WMV、FLV、MPEG、MPG、TS；实际可播放性取决于文件编码。普通用户和管理员均通过认证通道按需读取，支持大视频随机定位，无需先完整下载；关闭窗口即释放播放器和本机临时流地址。

文件编辑器左侧显示行号，⌘S / Ctrl+S 保存，有未保存修改时窗口标题后带星号、保存后星号消失，关闭窗口前会提示放弃或继续编辑。

macOS 风格桌面模式：把文件/文件夹拖出窗口即自动下载到本地目录（默认 `~/Downloads`，可在文件列表空白处右键「拖放下载目录…」修改并记住）；同名文件自动改成 `name (1).ext`；拖到窗口内的目录行或列表空白处仍是移动位置，不会下载；同一个文件可以在两个文件管理窗口之间拖动来移动位置；最大化后拖动标题栏或窗口边缘会自动还原为普通窗口并继续移动/缩放。

文件图标沿用 `assets/macos-icons/` 下的 macOS App 图标，`.txt` 使用 Notepad++ 图标（来源 https://macosicons.com/?icon=REshr27tbj），图标出处记录在 `assets/macos-icons/sources.json`。

桌面壁纸可以更换：**右键点桌面**或菜单栏 View 里选「更换壁纸…」挑一张本机图片，「恢复默认壁纸」回到内置的金门大桥照片。选中的图片会拷进应用容器目录（`wallpaper.jpg` 等），所以重启后仍然生效、也不依赖沙盒对原目录的授权；路径失效时自动回退默认壁纸。

桌面 Dock 里带一个**浏览器**应用：点开后可输入网址浏览网页（`http`/`https` 都支持，裸域名自动补 `https://`，本机/内网地址补 `http://`，非网址内容用 Bing 搜索），带前进、后退、刷新/停止和加载进度。页面由系统 **WKWebView** 原生渲染（`xingxun/web` 通道，macOS 端实现在 `MainFlutterWindow.swift`），不是 iframe/pseudo 实现；原生视图只在浏览器窗口位于最前时显示，最小化或切到别的窗口会自动隐藏，避免盖住其它界面。

文件管理支持**框选**：在列表空白处按下鼠标拖动，会画出选择矩形，扫过的条目一起选中（按住 ⌘ 或 Shift 则是在原有选择上追加）；从行上按下拖动仍然是拖动文件（跨窗口移动 / 拖出下载）。

文件管理工具栏的**本地文件**按钮会把本机目录映射出来：浏览本地文件和目录（点目录进入、点文件选中，可「选择目录…」授权其它位置），选中后可以「上传到远程」当前目录、「复制」到系统剪贴板（可直接粘贴到 Finder），也可以把远程选中的条目「远程文件下载到此」。浏览位置会被记住，下次打开直接回到上次的本地目录。

文件管理里**单击选中，再在同一行单击一次**就进入行内重命名（Finder 的交互）：输入框只预选主文件名（扩展名保留），回车提交、Esc 取消、点别处也放弃；改名走服务端 `rename`，其它窗口会一起刷新。**双击**或按**回车**是打开（目录进入、表格进表格编辑器、压缩包解压、其它预览），行菜单里也有对应入口。

文件管理的列表带标题栏（名称 / 大小 / 权限 / 修改时间），点击列头按该列排序，再点一次切换升序降序；默认按名称升序，与服务端返回顺序一致。

文件管理支持把系统剪贴板里复制的文件或文件夹直接上传到当前目录：在文件列表里按 ⌘V / Ctrl+V（或点工具栏的「粘贴上传」），剪贴板里没有文件时会给出提示。

文件管理里点击压缩包（或用行末菜单的「解压到…」）会先询问目标目录，然后在目标主机上后台解压并显示进度：支持 `.zip`、`.tar`、`.tar.gz`、`.tgz`、`.tar.bz2`、`.txz`、`.tar.xz`、`.gz`、`.bz2`、`.xz`；目标目录不存在时自动创建；默认不覆盖同名文件；软链接、硬链接和设备文件会被跳过；含路径穿越的成员会被拒绝；单次最多写出 4 GiB。解压由服务端 `python3`（镜像自带，不需要 `unzip`/`7z`）执行，脚本源码在 `desktop_client/tools/extract_archive.py`，通过 `python3 desktop_client/tools/embed_extract_script.py` 同步进客户端；脚本自测用 `python3 desktop_client/tools/extract_archive_selftest.py`。

概览页的「系统负载」卡片用三条进度条（1 / 5 / 15 分钟，按 CPU 核心数换算占用比例）和趋势图显示负载，数据来自 `/proc/loadavg` 与 `nproc`，客户端每 5 秒采样一次，不需要额外安装软件包。

概览页的「网络传输」卡片除接口汇总外，还按进程列出上传、下载的字节数和包数。数据由客户端在目标主机执行 `ss -t -u -n -p -i` 与 `ps -eo pid=,user=,comm=,etimes=` 取得，因此服务端需要 iproute2（`ss`）和 procps（`ps`），镜像已内置这两个包；服务运行在容器网络命名空间内时只能统计该命名空间中的进程，需要宿主机全量进程流量时应以 `--network=host --pid=host` 运行服务。统计口径：汇总来自 `/proc/net/dev`，只统计物理网卡（不含回环、容器和隧道接口）；进程表来自 `ss` 的活动 TCP 连接（UDP 没有对应计数），连接关闭后累计不再增长，数字按本次打开概览页后的采样累计。

## Linux 测试机镜像部署

镜像内包含 Rust 服务、Node.js 22、Playground 的 npm 依赖和文件预览组件（file viewer），不需要在目标机安装 Rust 或 Node。构建需要能访问 crates.io 和 npm registry；国内网络可先配置 Cargo/npm 镜像或给 Docker 构建配置代理。

```sh
./deploy/build-image.sh xingxun-aiops:0.1.0
# 等价于：docker build -t xingxun-aiops:0.1.0 .
```

离线导入到目标机：

```sh
docker save xingxun-aiops:0.1.0 | gzip > xingxun-aiops-image.tar.gz
# 目标机
docker load < xingxun-aiops-image.tar.gz
```

运行示例（服务只绑回环地址，通过 SSH 隧道访问）：

```sh
demo_dir=$(mktemp -d)
mkdir "$demo_dir/data"
(umask 077 && openssl rand -hex 32 > "$demo_dir/key")
: "${ADMIN_PASSWORD:?请先设置至少 12 位的管理员密码}"
sudo chown 65532:65532 "$demo_dir/data" "$demo_dir/key"
docker run -d --name xingxun-aiops-test --restart unless-stopped --read-only   --cap-drop ALL --security-opt no-new-privileges   -e ADMIN_USERNAME=admin -e ADMIN_PASSWORD   -p 127.0.0.1:18010:8010   --mount "type=bind,src=$demo_dir/data,dst=/data"   --mount "type=bind,src=$demo_dir/key,dst=/run/secrets/api-key,readonly"   xingxun-aiops:0.1.0
curl --fail http://127.0.0.1:18010/health
```

- 数据目录挂载到 `/data`，Playground 的模型配置和历史会话保存在 `/data/.api-ssh/playground.sqlite3`。
- `PLAYGROUND_DIR=/app/playground` 已在镜像里设置；AI 工作进程用镜像自带的 `node` 启动。
- 文件管理页的「Docker 管理」需要访问宿主机 Docker；如要启用，额外挂载 `-v /var/run/docker.sock:/var/run/docker.sock`，并自行在镜像里安装 `docker` CLI（镜像未内置）。
- 容器以 UID 65532 运行；宿主机密钥文件和数据目录需要允许该 UID 读取和写入。

镜像里只包含构建时的系统包：升级 `iproute2`、`procps` 等依赖后需要重新执行 `./deploy/build-image.sh` 构建镜像，再删除并重建容器（`docker rm -f xingxun-aiops-test`），已有容器不会自动获得新包。

### 统计宿主机全量进程流量

镜像已内置 iproute2（`ss`）和 procps（`ps`），概览页按进程统计网络收发量时不需要再在目标机单独安装。但容器默认只能看到自己的网络与 PID 命名空间，要统计宿主机上的全部进程还需额外放开：

```sh
docker run -d --name xingxun-aiops-test --restart unless-stopped \
  --network=host --pid=host \
  --read-only --cap-drop ALL --security-opt no-new-privileges \
  -e ADMIN_USERNAME=admin -e ADMIN_PASSWORD \
  -e LISTEN=127.0.0.1:8010 \
  --mount "type=bind,src=$demo_dir/data,dst=/data" \
  --mount "type=bind,src=$demo_dir/key,dst=/run/secrets/api-key,readonly" \
  xingxun-aiops:0.1.0
curl --fail http://127.0.0.1:8010/health
```

- `--network=host` 时 `-p` 会被忽略，服务直接监听宿主机地址，因此这里用 `LISTEN=127.0.0.1:8010` 只绑回环；镜像自带的健康检查固定访问 `127.0.0.1:8010`，改成别的端口会一直显示 unhealthy。
- `ss -p` 要把套接字归属到进程，需要能读其它进程的 `/proc/<pid>/fd`；以 UID 65532 运行时通常只能列出套接字、拿不到宿主机进程名。需要完整归属时再放宽隔离（例如 `--user 0:0 --cap-add DAC_READ_SEARCH`），属于按需取舍。
- `ps` 的账号名按容器内 `/etc/passwd` 解析，宿主机上的用户可能显示为 UID 数字。
- 不需要宿主机全量流量时用上面的默认示例即可；两种模式都不影响其它面板。

浏览器在管理员电脑运行时，可通过 SSH 本地转发访问内置网页。例如连接测试机后保持该会话打开。

```sh
ssh -NT -L 127.0.0.1:18010:127.0.0.1:8010 fred@192.168.50.108
```

打开 http://localhost:18010 。如需独立部署前端，将 web 目录内容复制到本机或服务器的静态站点，将同源 /v1/ 请求反向代理到选定 Rust 服务的 /v1/ 路径。远程网页入口需要 HTTPS，以提供可信页面和浏览器 Web Crypto 环境。代理的请求体上限应至少为 8 MiB，并允许 `/v1/term` 的 WebSocket Upgrade 透传。目标由部署配置指定。

## Shell 与 Web 终端

Shell 页面有两种用法，命令都由本机进程直接执行，不经过 ssh。

- 单次命令：任意命令交给 `/bin/sh -c`，首次工作目录为 `BROWSE_HOME`（未设置时为 `HOME`）。服务端通过一个额外的管道回报命令结束时的 `$PWD`，浏览器在下次请求中带回，因此 `cd` 后的目录会保留。stdout 与 stderr 各截断到 1 MiB，命令运行超过 30 秒会被终止并标记 `timed_out`。vim、less、htop 等需要终端的交互式程序会直接返回提示，请改用「连接终端」。
- 持续终端：点「连接终端」时服务端在本机 `forkpty` 启动 `$SHELL`（未设置时为 `/bin/sh`），浏览器通过 WebSocket `/v1/term` 与它交互。终端是完整的 PTY，支持光标控制、颜色和全屏程序；`xterm.js` 已放在 `web/vendor`，页面不加载外部 CDN。

终端帧同样加密：`/v1/call` 的 `terminal` 操作返回一次性会话 ID 和 32 字节随机盐，双方用 HKDF 从主密钥、盐和方向标签派生出请求/响应两个 AES-256-GCM 密钥。WebSocket 上的每条二进制帧为 12 字节 nonce 加 GCM 密文，序号从 0 严格递增，服务端拒绝乱序、重放或校验失败的帧。会话票据 60 秒内有效且只能使用一次；服务端同时最多 4 个终端会话，超出时返回 429。

## Playground（AI 助手）

Playground 页面用自然语言查询服务器状态、执行命令和读取文本文件，回复通过 `/v1/playground` 逐段加密流式返回。模型配置与历史会话保存在 `FILE_ROOT/.api-ssh/playground.sqlite3`，可用 `PLAYGROUND_DB` 覆盖路径；页面「模型设置」里填写 endpoint、模型名和密钥。

AI 逻辑由 Node 工作进程执行：`PLAYGROUND_DIR` 指向包含 `agent.mjs` 的目录（默认 `playground`），`PLAYGROUND_NODE` 指定 node 可执行文件（默认取 `PATH` 里的 `node`）。部署时在该目录执行 `npm install`，需要 Node.js 22.19+。`deploy/start.sh` 会自动从 `~/.nvm` 选择最高版本的 v22 Node。

## 消息和身份

网页和服务端分别使用 Web Crypto 与 Rust 的 aes-gcm、hkdf 库。服务端为每次调用签发 60 秒内有效的一次性随机挑战。双方用挑战、预共享密钥和方向标签派生 AES-256-GCM 请求及响应密钥。服务重启会清除所有未使用的挑战。外层 JSON 携带挑战、IV 和密文，业务操作和数据位于密文内。该应用层消息格式尚未经过独立安全审查。更换密钥文件后重启服务以启用新密钥。

## 本机验证

```sh
cargo build --locked
node tests/smoke.mjs
```

测试使用 Node.js 22.13 或更高版本并临时启动回环服务，执行加密文件往返、覆盖保护、目录边界、错误密钥、消息重放和响应篡改检查。中断后重新选择原文件即可恢复上传。下载续传需使用支持文件保存选择器和私有文件系统的浏览器（如桌面 Chrome），保留原站点数据并再次下载同一文件即可复用缓存块。浏览器需有足够的站点存储空间；不支持保存选择器时仅支持最多 4 MiB 的普通下载。冒烟测试还会建立加密终端会话并执行一条命令。多身份权限、归档、Docker 管理和电源管理仍在产品需求范围内，尚未实现。

### 桌面内置浏览器（本地渲染、服务器出口）

macOS 14 及以上客户端使用本地 WKWebView，浏览器窗口单独配置认证 SOCKS5 代理，不改变系统代理。网页、脚本、图片及 HTTPS 连接经加密 WebSocket 通道 `/v1/browser-proxy` 转发，由所选服务器解析域名、建立 TCP 连接。HTTPS 仍由客户端与目标网站完成握手，保留目标网站的证书校验；代理失败时禁止直连回退。浏览器使用临时独立数据存储，并禁用页面 WebRTC 接口，避免 UDP 绕过 TCP 代理。

该功能需要配套升级 Rust 服务。代理票据通过现有加密 API 的 `browserproxy` 操作签发，30 秒过期、只能使用一次，收发帧分别派生 AES-GCM 密钥并验证序号。不需要启动服务端 Chromium、VNC 或额外开放代理端口。反向代理应保留 Host、Origin，并为 `/v1/browser-proxy` 转发 WebSocket Upgrade。

访问 `127.0.0.1`、`localhost` 或 `::1` 时，客户端会为对应端口建立仅监听本机回环地址的 TCP 映射，再经同一加密通道访问服务器回环服务。同一服务器的多个浏览器窗体共享映射，最后一个窗体关闭时释放端口；本机端口已被占用或已映射到另一服务器时会明确报错，不会误访问本机服务。


### 桌面自动构建、发布与管理入口

推送 `main` 后，[GitHub Actions](https://github.com/fredliu168/aiops/actions/workflows/desktop.yml) 自动运行客户端测试并构建 macOS Universal DMG 与 Windows x64 ZIP。两个平台全部成功后自动发布 [GitHub Release](https://github.com/fredliu168/aiops/releases/latest)，包含安装包和 SHA-256；运行记录的 Artifacts 也保留 14 天。每次发布绑定实际构建提交，详见 [跨平台构建说明](docs/desktop-builds.md)。

公网 HTTPS 仅提供客户端协议接口；Web 管理页面仅在服务器本机 `http://127.0.0.1:8011` 开放，不能通过公网 IP 打开。访问与部署配置见 [入口访问策略](docs/access-policy.md)。服务端镜像构建不再安装 noVNC，旧远程浏览器会话已移除；客户端本地浏览器代理继续保留。

服务端与客户端的后续开发优先级见 [检查清单](docs/review-2026-12-09.md)。
