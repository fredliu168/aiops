# 星巡异地组网（双机测试版）

两台电脑各运行一个星巡组网进程，获得一对虚拟 IPv4。系统应用可按地址使用 SSH、文件共享或远程桌面。桌面端在「系统设置 → 异地组网」中管理本机进程，断开星巡运维服务器或退出桌面界面不会终止组网。关闭网卡进程才会释放虚拟接口。

默认只在两台电脑之间建立一条三层隧道，使用 `10.231.247.0/30`，A 为 `10.231.247.1`，B 为 `10.231.247.2`。不改变默认网关或 DNS，不发布办公室内其他设备的网段，不转发二层广播或自动发现。启用前确认两地现有 LAN、VPN 及静态路由均未占用此段。现阶段每个中转实例仅支持一对设备。

**只配对相互信任的电脑。** 组网进程检查内层源、目的地址和 IPv4 长度，但没有按应用或端口限制访问。使用操作系统防火墙限制虚拟接口可达的服务，并保留 SSH 身份验证、SMB 共享权限和远程桌面登录。请勿将办公服务端口直接开放给公网。该版本尚未经过独立安全审计。

## 预编译工具包

两台 Apple Silicon Mac 与一台 Linux x86_64 主机可使用工具包中的 `prepare-macs.sh`。先核对三台机器、SSH 主机指纹和目标地址，确保两条 SSH 连接已在当前用户下受信任。服务器安全组和防火墙放行 TCP、UDP 27966。UDP 用于获知公网映射，实际直连使用两台电脑各自的 UDP 端口。

在本机解压目录执行以下命令，以实际主机和 Mac 的 SSH 端口替换示例值。

```sh
bash prepare-macs.sh ubuntu@203.0.113.10 fred@127.0.0.1 51234
ssh -t ubuntu@203.0.113.10 'cd ~/.xingxun-lan && ./xingxun-lan-linux relay relay.json'
```

脚本在三台设备的用户主目录下新建 `~/.xingxun-lan`，生成并分发各自的配置和程序。已有目录时停止。脚本不启用常驻服务。第二条命令前台运行中转，请保留窗口。在两台 Mac 上分别执行下列命令，在本机终端完成管理员授权。

```sh
~/.xingxun-lan/start-mac.command
```

启动脚本会显示本机控制码。打开新版星巡的「系统设置 → 异地组网」，输入该设备的控制码绑定。按 Control+C 停止对应的前台进程。可用 `~/.xingxun-lan/xingxun-lan panel-key ~/.xingxun-lan/node.json` 在本机再次查看控制码。控制码只用于操作本机进程，不要把组网配置、星巡运维密钥或 SSH 密码填到该输入框。

## 在两台 Mac 上常驻运行客户端

每台 Mac 使用自己的配对配置。已完成常驻安装的电脑可以直接访问对端虚拟 IP，无需再执行配对或前台启动脚本。桌面端绑定控制码后可查看路径、暂停组网或切换中转模式。

首次安装时，将 [install-mac.command](../lan/tools/install-mac.command)、Mac 版 `xingxun-lan` 和本机的 `node.json` 放在权限为 700 的 `~/.xingxun-lan/` 中。手工配对时，A 的 `node.json` 来自 `a.json`，B 来自 `b.json`。配置权限为 600。先停止前台节点，再在两台电脑上分别以登录用户执行以下命令。

```sh
cd ~/.xingxun-lan
./install-mac.command --check
./install-mac.command
```

在 macOS 系统窗口中完成管理员授权。通过交互式 SSH 终端安装时，可用 `./install-mac.command --terminal` 调用本机 sudo。安装程序会保留已存在的服务，遇到同名文件时停止。

客户端由系统级 launchd 任务 `com.xingxun.lan` 启动并保活。创建虚拟网卡后，进程切换为安装用户的 UID 和 GID。系统使用 `/Library/PrivilegedHelperTools/com.xingxun.lan/` 下由 root 持有的程序和配置副本。修改用户目录中的文件不会改变已安装的服务。

```sh
# 查看服务状态和虚拟地址
launchctl print system/com.xingxun.lan
ifconfig | grep 'inet 10\.231\.247\.'

# 在本机查看桌面端控制码，请勿转发
~/.xingxun-lan/xingxun-lan panel-key ~/.xingxun-lan/node.json

# 查看最近的组网日志
sudo tail -n 20 /Library/PrivilegedHelperTools/com.xingxun.lan/node.log
```

停止服务会断开通过虚拟网段建立的连接。请在本机或独立的管理通道中执行 `sudo launchctl bootout system/com.xingxun.lan`。可用 `sudo launchctl bootstrap system /Library/LaunchDaemons/com.xingxun.lan.plist` 恢复。保留启动项时，下次开机会自动加载。

## Windows x64 客户端

完整桌面包解压后运行 `xingxun_desktop.exe`。从「我的服务器」直接使用 HTTPS 或 SSH 时无需安装驱动。需要跨办公室的虚拟 IP 时，进入「系统配置 → 异地组网 → 打开组网工具目录」。也可以单独解压组网包，进入其中的 `lan` 目录。

1. 获取只分配给本机的节点配置（`a.json` 或 `b.json`）。**已在运行的两台 Mac 占满同一个中转实例时，请勿复用它们的配置。** 新配对需要另一组密钥、独立端口的中转和对应的对端节点。迁移现有节点时须先停掉旧电脑上的同一身份，确保两台设备不会同时使用同一份配置。
2. 在 Windows 10/11 x64 上运行 `Install.cmd`，通过 UAC 后选择本机的 JSON。安装程序检查文件、保护目录，向系统注册 `XingxunLAN` 服务并启动。服务使用 LocalSystem 权限创建 `Xingxun LAN` 虚拟网卡。此版本的 Windows 转发进程也以该权限运行。仅安装可信来源的包，核对 ZIP 的 SHA-256。若组织策略禁止脚本执行，请联系管理员审核。
3. 将安装窗口显示的本机控制码填入星巡的异地组网页。可通过 `PanelKey.cmd` 再次查看。不要将本机控制码当作 HTTPS 服务密钥。未绑定 UI 时组网服务仍可独立运行。
4. 用 `Get-Service XingxunLAN` 查看服务状态，使用 `Get-NetIPAddress -InterfaceAlias 'Xingxun LAN' -AddressFamily IPv4` 核对地址。在星巡中确认对端在线、当前路径和往返延迟。连接已启用的服务可用 `Test-NetConnection 10.231.247.2 -Port 22`，替换为实际对端和端口。安装程序不会修改防火墙、默认网关或 DNS。

`Stop.cmd` 停止客户端至下次开机，`Start.cmd` 启动已安装的客户端。`Uninstall.cmd` 经确认后关闭、注销服务并清除安装目录中的配置副本，保留原始配对文件。更新客户端前保留原始 JSON。不要在依赖该虚拟网络的远程终端里停止或卸载节点。

安装目录为 `%ProgramFiles%\Xingxun LAN`，只允许管理员和系统访问其中的文件。服务启动失败时，错误码 2 表示配置不可用，4 表示驱动、网卡名或私有网段冲突，5 表示本机控制端口绑定或事件循环异常。启动前可用 `PowerShell.exe -NoProfile -File .\Manage.ps1 -Action Check` 核对安装文件。包内包含 [Wintun 官方签名驱动](https://www.wintun.net/) 和许可文件，驱动仅用于读写三层网络包。星巡自行处理配对、探测和中转。

### 构建 Windows 组网包

在 Windows x64 构建机的仓库根目录执行下列 PowerShell 命令。打包工具要求使用新目录，默认下载并核对 Wintun 0.14.1 的 SHA-256，离线时可传 `--wintun-zip` 指定原版 ZIP。

```powershell
cargo test --locked --manifest-path lan/Cargo.toml
cargo build --release --locked --manifest-path lan/Cargo.toml
python -B lan/tests/test_package_windows.py
python lan/tools/package_windows.py --zip dist/xingxun-lan-windows-x64.zip
PowerShell.exe -NoProfile -File dist/windows-lan/lan/Manage.ps1 -Action Check
```

按[桌面构建指南](desktop-builds.md)构建 Flutter Windows Release 后，在仓库根目录运行 `python desktop_client/tools/package_windows.py --lan-dir dist/windows-lan/lan`，将桌面应用和组网工具打进同一份 ZIP。

## 在 Ubuntu 上常驻运行中转

已部署常驻服务时，继续使用原配对文件，跳过「首次配对」和「启动中转」。重复初始化会生成另一组密钥。启动两台电脑的节点仍需分别授权创建虚拟网卡。

首次安装时，在服务器的私有目录中准备 Linux 版 `xingxun-lan-linux`、同一组配对的 `relay.json` 和 [xingxun-lan.service](../lan/tools/xingxun-lan.service)。不要上传两台电脑的节点配置。以下命令已在 Ubuntu 的 systemd 255 上验证。先停止前台中转，并确认端口及安装路径空闲。

```sh
set -e
sudo mkdir -m 700 /etc/xingxun-lan
sudo install -o root -g root -m 600 relay.json /etc/xingxun-lan/relay.json
sudo install -o root -g root -m 755 xingxun-lan-linux /usr/local/bin/xingxun-lan
sudo install -o root -g root -m 644 xingxun-lan.service /etc/systemd/system/xingxun-lan.service
sudo systemd-analyze verify /etc/systemd/system/xingxun-lan.service
sudo systemctl daemon-reload
sudo systemctl enable --now xingxun-lan.service
```

systemd 使用独立的动态账号运行中转，在 `/run/xingxun-lan` 下创建权限为 0600 的配置副本。进程退出后约 5 秒自动重启。通过 `sudo systemctl stop xingxun-lan` 主动停止时会保持停止，直到手动启动或下次开机。修改服务器上的配置后，用 `sudo systemctl restart xingxun-lan` 重新载入。

```sh
systemctl is-enabled xingxun-lan
systemctl is-active xingxun-lan
sudo ss -lnutp 'sport = :27966'
sudo journalctl -u xingxun-lan -n 20 --no-pager
```

正常时前两项分别返回 `enabled` 和 `active`，同一个进程监听 TCP 和 UDP。再按下方「连接路径和验收」在两端运行 `probe` 验证实际通信。

## 从源码构建及手工配对

[组网程序](../lan/) 有独立的 Cargo 清单和锁文件。分别在各目标平台使用 Rust 2024 工具链构建。Linux 中转可加 `--no-default-features` 省略网卡支持。桌面 UI 按[桌面构建指南](desktop-builds.md)构建。

```sh
cargo build --release --locked --manifest-path lan/Cargo.toml
```

将对应平台的 `lan/target/release/xingxun-lan` 放到各自的私有目录，以下命令在该目录执行。只在可信电脑上初始化一次。最后一个参数为可选的 /30 私有网段首个可用地址。

```sh
./xingxun-lan init 203.0.113.10:27966 "$HOME/office-pair" 10.231.247.1
```

使用已验证的 SSH 安全分发文件。Unix 下目录权限为 700，配置文件权限为 600。保持密钥和配置在版本库外。

| 设备 | 仅需的文件 | 启动方式 |
| --- | --- | --- |
| 公网服务器 | `relay.json` | `./xingxun-lan relay relay.json` |
| A | `a.json` | `sudo ./xingxun-lan node a.json` |
| B | `b.json` | `sudo ./xingxun-lan node b.json` |

中转使用普通用户权限，无需网卡或运维密钥。macOS 和 Linux 节点通过 sudo 创建虚拟网卡后切换回原用户。Linux 需要可用的 `/dev/net/tun`。仅在已授权设备上运行。Windows 安装和验证见上方 Windows x64 客户端章节。

通过 `./xingxun-lan panel-key a.json` 或 `./xingxun-lan panel-key b.json` 获取本机控制码。桌面端验证后写入本机安全存储。控制接口仅监听 `127.0.0.1:27967`，使用一次性随机挑战和 HMAC-SHA256 对请求、响应进行认证。不要转发此端口。遗失设备或配置泄露时应停止中转和旧节点，重新生成整组配置，替换三个角色的密钥，并在桌面端忘记旧控制码。

## 连接路径和验收

1. 需要先排查网络时，在两台电脑的节点均未运行时，将各自命令中的 `node` 换成 `probe`，省略 sudo，在约 30 秒内先后启动。预编译脚本准备的配置名统一为 `node.json`。探测使用 1280 字节随机回显，不创建网卡。两端均可追加 `--relay-only` 进行对照测试。
2. 查看 `direct_replies` 和 `relay_replies`。前几个包可能先走服务器。仅 `public_candidate` 为真只表示收到了对端映射地址。实际通过 UDP 验证后才显示直连。`same_lan` 为真表示使用了本地子网地址。若始终中转，请检查双方的 UDP 出站及回包策略、已有 VPN 的路由和 NAT 类型。公网服务器端口可达无法保证两端可以互相直连。
3. 两端启动 `node` 后，在 A 执行 `ping 10.231.247.2`，B 执行 `ping 10.231.247.1`。若系统防火墙禁用 ICMP，可直接连接已授权的 SSH 或 SMB。点击星巡「连接 SSH」会预填对端虚拟地址，仍需验证主机指纹。Finder 中可用 `smb://10.231.247.2` 访问 B 已启用的文件共享。原有 HTTPS 端口映射和内置远程桌面的传输链路保持原状。
4. 「仅使用服务器中转」会重建连接，可能短暂影响现有传输。「暂停组网」停止互访并保留虚拟网卡。「忘记控制码」仅删除本机界面绑定。暂停和手动选路仅在当前进程内生效。

### 协议边界

星巡实现配对、协调、候选地址交换、UDP 探测和自动切换。通过 [tun-rs](https://docs.rs/tun-rs/latest/tun_rs/) 操作系统虚拟网卡，通过 [snow](https://docs.rs/snow/latest/snow/) 实现 Noise 会话。每台设备使用独立的中转登录密钥，端到端会话使用另一把仅两台电脑共享的随机密钥。两层会话均使用 `Noise_NNpsk0_25519_ChaChaPoly_SHA256`。重连时重新握手。消息使用独立方向的密钥、区分路径的序号及防重放窗口。

TCP 控制连接负责认证、交换单次 UDP 地址登记凭据及转发端到端密文。服务器可获知连接地址、时序和中转流量大小。设备还通过端到端加密通道交换有限的本地地址。节点每秒检查路径，收到有效回包后可转为直连，约 5 秒未获直连确认会回落到 TCP 中转。切换期间可能丢包。直连时控制连接和少量探测仍经过服务器，服务器离线会导致会话重建。本版依赖该协调服务在线。

## 开发验证

```sh
cargo test --locked --manifest-path lan/Cargo.toml
cargo clippy --locked --manifest-path lan/Cargo.toml --all-targets -- -D warnings
(cd desktop_client && flutter test --no-pub test/lan_client_test.dart test/settings_navigation_test.dart test/port_mappings_test.dart)
```

Linux 上可用 `sudo bash lan/tests/netns.sh lan/target/release/xingxun-lan` 测试虚拟网卡，需要 unshare、nsenter、ip、ping、Python 3 和 TUN。该测试在临时网络命名空间中验证直连、1 MiB TCP 数据、断路自动中转、恢复直连、暂停和强制中转。
