# 星巡 Windows 远程桌面

在被控电脑上运行 `xingxun-aiops.exe`，在控制电脑上运行新版星巡桌面客户端。Windows 服务端只提供远程桌面。登录后直接进入桌面连接页，不需要配置 Linux 文件目录、Shell 或数据库。

| 模式 | 连接前准备 | 用途 |
| --- | --- | --- |
| Windows | 在已登录且解锁的 Windows 10 或 11 桌面启动服务端 | 同步查看和操作当前用户的主屏幕，无需启用系统 RDP |
| RDP | 主机支持并已启用远程桌面，在本机 TCP 3389 监听 | 使用 Windows 账号和密码登录，客户端内置 RDP |

**只有可信人员才能持有连接密钥。** 原生模式下，持有者可以看到桌面内容并以当前用户的权限操作键鼠。使用普通用户运行，保留控制台窗口。停止远程控制时点客户端的「退出控制」。要停止提供服务，在服务端窗口按 Ctrl+C。

## 1. 启动服务端

下载对应提交的 Windows 服务端包并解压。如果从源码构建，请在 Windows 上安装 Rust 稳定版和 Visual Studio 的「使用 C++ 的桌面开发」工作负载，在仓库根目录执行以下 PowerShell 命令。

```powershell
cargo test --locked
cargo build --release --locked
Copy-Item .\deploy\windows\Caddyfile .\target\release\Caddyfile
Set-Location .\target\release
```

在解压目录或上述构建目录运行服务端。请直接在要控制的 Windows 用户会话中启动，不要注册成后台系统服务。

```powershell
.\xingxun-aiops.exe
```

默认监听 `127.0.0.1:8010`。首次运行在 `%LOCALAPPDATA%\Xingxun\desktop.key` 创建一个随机密钥，后续重用。也可在启动前设置 `KEY_FILE` 指向已有的 64 位十六进制密钥文件。用另一个 PowerShell 窗口检查本机服务。

```powershell
Invoke-RestMethod http://127.0.0.1:8010/health
```

返回 `ok` 即可继续。要更换密钥，停止服务、替换密钥文件，再启动服务并更新客户端。

## 2. 配置 HTTPS

已有 HTTPS 反向代理时，将 `/health`、`/v1/challenge`、`/v1/call` 转发到上述监听地址。对 `/v1/windows-desktop` 和 `/v1/browser-proxy` 透传 WebSocket 升级、查询参数、Host、Origin 和 Sec-WebSocket-Protocol。请避免记录包含票据的查询字符串。

在局域网或虚拟网络里也可使用随包的 `Caddyfile`。从 [Caddy 官网](https://caddyserver.com/download) 下载 Windows x64 程序，命名为 `caddy.exe`，放在 `Caddyfile` 旁。在该目录打开第二个 PowerShell 窗口，把示例 IP 换成被控电脑实际的局域网或虚拟网 IPv4 地址。

```powershell
$env:WINDOWS_DESKTOP_HOST = '192.168.1.23'
.\caddy.exe run --config .\Caddyfile
```

示例仅绑定指定地址，未设变量时绑定本机回环地址。仅允许可信客户端访问 TCP 9443，无需对外开放 8010 或 3389。保持两个控制台窗口运行。

示例使用 [Caddy 本地 CA](https://caddyserver.com/docs/automatic-https#local-https) 并关闭自动安装信任。按 [Caddy 默认数据目录](https://caddyserver.com/docs/conventions#data-directory)，在同一 Windows 用户下，将 `%APPDATA%\Caddy\pki\authorities\local\root.crt` 通过可信渠道复制到控制电脑。只复制这个公开证书，勿复制 CA 私钥。

## 3. 连接和操作

1. 在星巡桌面客户端「我的服务器 → 添加服务器」填写 HTTPS 地址，如 `https://192.168.1.23:9443`。使用示例代理时，在高级 TLS 设置中导入 `root.crt`，保持证书校验开启。
2. 将服务端密钥文件中的 64 个十六进制字符填入连接密钥，保存并连接。请勿在远程会话中打开密钥文件或将其贴入聊天。
3. 选择 **Windows**，设置分辨率上限和刷新率，点「连接」。控制中心可调整画面、全屏或退出控制。桌面模式下关闭窗口后可从 Dock 的 Apps 再次打开远程桌面。
4. 选择 **RDP** 时填写 Windows 用户名（支持 `域名\用户名`）和密码。仅允许转发到被控电脑的 `127.0.0.1:3389`。遇到不受信任的 RDP 证书时，请先向管理员核对 SHA-256 指纹。

## 范围与排查

- 原生模式使用 GDI 采集主显示器，按比例缩小为 JPEG。默认宽度上限为 1440 像素，默认每秒最多 8 帧。静止画面跳过重复帧。带宽不足时可选 1280 × 720 和 5 FPS。显示尺寸变化时重新采集。单次会话最长 1 小时。
- 键盘按物理键位转发。Mac 的 ⌘ 对应 Windows 键，复制粘贴使用 Ctrl+C 和 Ctrl+V。支持鼠标移动、三键、拖动和双向滚动。原生模式不传音频、文件剪贴板或 Ctrl+Alt+Del。
- 遇到锁屏、UAC 安全桌面或 Windows 拒绝输入时，请在主机本地处理后重新连接。普通权限进程受 [Windows SendInput 权限限制](https://learn.microsoft.com/windows/win32/api/winuser/nf-winuser-sendinput)，无法操作更高权限的窗口。
- 若可登录但看不到画面，检查服务端是否在目标用户桌面运行、屏幕是否已解锁、代理是否保留了 WebSocket 请求头和端口。若证书报错，核对 IP 地址和导入的 CA。
