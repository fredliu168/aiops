# 星巡AI智能运维 测试版本

Rust 服务内置中文网页，管理员可浏览一个配置好的文件目录，上传新文件及下载已有文件。每个文件上限 10 GiB，每块最多 4 MiB，单个目录最多列出 4096 项。文件写入成功后才以目标名称发布，同名上传会失败。每个服务实例使用独立的管理密钥。完整产品范围见 [REQUIREMENTS.md](REQUIREMENTS.md)。

## 本机运行

需要 Rust 工具链。以下命令从项目根目录执行，创建独立测试目录与密钥文件。

```sh
demo_dir=$(mktemp -d)
mkdir "$demo_dir/data"
(umask 077 && openssl rand -hex 32 > "$demo_dir/key")
KEY_FILE="$demo_dir/key" FILE_ROOT="$demo_dir/data" cargo run --locked --release
```

在浏览器打开 http://localhost:8010，从上面的 key 文件读取 64 位十六进制密钥并输入连接框。当前标签页刷新后自动验证并恢复登录，退出登录后清除会话密钥。服务默认监听回环地址。

## 多主机管理

在登录页点击「主机管理」，或登录后点击顶栏中的当前主机地址。为每台主机填写名称、管理地址和该服务自己的 64 位十六进制密钥。地址可以使用 HTTPS 域名、带端口的 IP 或本地 SSH 隧道入口。例如，两条隧道可以分别绑定到 `http://127.0.0.1:18113` 和 `http://127.0.0.1:18114`。直接填写远程 IP 时默认使用 HTTPS，管理入口需提供浏览器信任的证书。

点击「连接」会在独立标签页打开所选主机的管理界面，各目标需部署支持多主机登录的版本。主机目录保存在添加它的浏览器站点。默认密钥仅在当前标签页会话中保存，勾选「在本浏览器长期保存此密钥」后会写入该站点的本地存储。删除配置只移除本地记录。

## Flutter Desktop 本地客户端

![macOS 桌面模式：文件管理、服务器监控和多窗体编辑](docs/images/desktop-client.png)

桌面模式支持多个窗体同时显示，可拖动移动、调整大小，并通过 Dock 切换文件管理、监控、Terminal 和编辑器。

![桌面多窗体：Terminal、Playground 和系统配置](docs/images/desktop-terminal-playground-system.png)

Terminal、Playground 和系统配置可并排使用，便于执行服务器命令、查看 AI 运维结果，以及管理 SSH 服务和监听端口。

![桌面内置浏览器：本地渲染网页，通过服务器出口访问](docs/images/desktop-browser.png)

内置浏览器在客户端本地渲染网页，通过当前服务器的 IP、协议和端口建立加密转发通道；支持网址搜索、前进后退、网页标题同步，以及选中文字后复制到本机剪贴板。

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
sudo chown 65532:65532 "$demo_dir/data" "$demo_dir/key"
docker run -d --name xingxun-aiops-test --restart unless-stopped --read-only   --cap-drop ALL --security-opt no-new-privileges   -p 127.0.0.1:18010:8010   --mount "type=bind,src=$demo_dir/data,dst=/data"   --mount "type=bind,src=$demo_dir/key,dst=/run/secrets/api-key,readonly"   xingxun-aiops:0.1.0
curl --fail http://127.0.0.1:18010/health
```

- 数据目录挂载到 `/data`，Playground 的模型配置和历史会话保存在 `/data/.api-ssh/playground.sqlite3`。
- `PLAYGROUND_DIR=/app/playground` 已在镜像里设置；AI 工作进程用镜像自带的 `node` 启动。
- 文件管理页的「Docker 管理」需要访问宿主机 Docker；如要启用，额外挂载 `-v /var/run/docker.sock:/var/run/docker.sock`，并自行在镜像里安装 `docker` CLI（镜像未内置）。
- 容器以 UID 65532 运行；宿主机密钥文件和数据目录需要允许该 UID 读取和写入。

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


### 桌面自动构建与管理入口

推送 `main` 后，[GitHub Actions](https://github.com/fredliu168/aiops/actions/workflows/desktop.yml) 自动运行客户端测试并构建 macOS Universal DMG 与 Windows x64 ZIP。安装包和 SHA-256 可在运行记录的 Artifacts 下载，详见 [跨平台构建说明](docs/desktop-builds.md)。

公网 HTTPS 仅提供客户端协议接口；Web 管理页面仅在服务器本机 `http://127.0.0.1:8011` 开放，不能通过公网 IP 打开。访问与部署配置见 [入口访问策略](docs/access-policy.md)。服务端镜像构建不再安装 noVNC，旧远程浏览器会话已移除；客户端本地浏览器代理继续保留。

服务端与客户端的后续开发优先级见 [检查清单](docs/review-2026-12-09.md)。
