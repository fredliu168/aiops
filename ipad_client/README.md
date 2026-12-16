# 星巡运维 · iPad

独立的 SwiftUI 客户端，支持 iPadOS 17 及以上版本，直接连接[星巡 Rust 服务](../README.md)。桌面沿用 macOS 客户端的壁纸、菜单栏和 Dock。同一桌面的工具共享一次服务器连接，可同时打开多个工具窗口。

![iPad 横屏下的服务器概览，使用离线演示数据](Preview/Overview.png)

## 启动

1. 在 Mac 上用 Xcode 打开 [XingxunPad.xcodeproj](XingxunPad.xcodeproj)，选择 XingxunPad 方案和一台 iPad 模拟器，按 ⌘R。真机运行前在 Signing & Capabilities 中选择自己的签名团队，按需要修改 Bundle Identifier。
2. 点「体验离线演示」即可浏览示例主机、预览文件、模拟启停容器、试用命令和诊断。演示不访问网络，退出后清空。
3. 连接实际服务时，输入完整的 HTTPS 地址和服务端 KEY_FILE 中的 64 位十六进制密钥。密钥拥有服务账号的操作权限。客户端只在当前会话内持有密钥，断开后需重新输入。

支持反向代理路径前缀，例如 `https://ops.example.com/xingxun`。请使用系统信任的证书和最终地址，客户端拒绝 HTTP 重定向。明文 HTTP 仅限 localhost、127.0.0.1 和 [::1]。模拟器可通过 127.0.0.1 连接 Mac 上的服务，真机的回环地址指向 iPad 自己。

代理需保留以下路径相对于前缀的映射，允许至少 8 MiB 的请求体。

- `POST /v1/challenge` 和 `POST /v1/call` 用于单次挑战和加密请求。
- `GET /v1/term` 需要 WebSocket Upgrade 和原始查询参数，用于一次性终端票据。
- `POST /v1/playground` 返回逐帧加密的流式回复，建议关闭代理响应缓冲。

## 工作区

- 点 Dock 图标打开工具或恢复窗口，图标下方的圆点表示窗口仍然打开。也可用顶部「窗口」菜单切换工具，在「显示」菜单切换浅色、深色或跟随系统。
- 点红色按钮关闭窗口，黄色按钮最小化，绿色按钮最大化或还原。双击标题栏也能切换最大化。切换工具或最小化会保留终端、进行中的文件传输和对话草稿。
- 宽屏下拖动标题栏移动窗口，拖动工具窗口右下角调整大小，轻点后方窗口将其前置。轻点桌面空白处可以收起所有窗口。分屏宽度或可用高度不足时只显示前台窗口。

| 快捷键 | 页面 | 操作 |
| --- | --- | --- |
| ⌘1 | 服务器概览 | 查看主机、内存、系统盘、负载和最近一分钟的网络流量。每 5 秒刷新，可暂停或选网卡。 |
| ⌘2 | 文件 | 在 Finder 风格的列表与图标视图间切换，用路径栏返回上级目录，搜索已载入的文件，预览文本和图片，与系统「文件」App 互传。 |
| ⌘3 | 容器 | 按名称、镜像、端口或状态筛选，每 10 秒刷新。确认后启停容器或删除已停止的容器。 |
| ⌘4 | 终端 | 发送单次命令，或连接交互终端。快捷命令只填入编辑框，点「执行」或按 ⌘↩ 提交。 |
| ⌘5 | AI 诊断 | 使用服务端配置的默认模型和只读诊断工具。点发送或按 ⌘↩，可随时停止接收回复。 |

- 主机指标依赖 Linux 的 /proc 和 df，流量通过固定的只读 Shell 命令采集。只能看到服务所在网络命名空间的网卡。切换页面或进入后台会暂停监控采样。缺少这些指标时仍可使用文件和终端。
- 文件按每页 100 项载入。支持预览不超过 4 MiB 的 UTF-8 文本和图片，文本最多显示前 65,536 个字符。单文件上传下载上限为 10 GiB，不覆盖同名文件。导出前需留够本地临时空间。取消后重新传输，未完成的上传可能在服务端留下隐藏的 .api-part- 临时文件。
- 容器管理需要服务账号可访问 Docker CLI。删除会丢失容器可写层。操作若超时，请先刷新并核实实际状态。
- 单次命令延续工作目录，保留最近至多 40 条记录。断开连接无法保证终止已经提交的命令。交互终端另起 Shell，点终端唤起键盘，旋转或缩放窗口自动调整行列。复制时优先取选区，无选区时复制可见屏幕。
- 诊断会把问题和相关数据交给服务端配置的模型，发送前请检查是否包含敏感信息。每轮发送最近至多 23 条消息，合计不超过 64 KiB。客户端不保存历史会话。

## 验证

工程已提交，日常开发无需生成工程或下载第三方 Swift 包。交互终端复用仓库的 [xterm.js 资源](../web/vendor)，壁纸和图标复用 [桌面客户端资源](../desktop_client/assets)，请保留相对路径。图标作者及出处见[来源清单](../desktop_client/assets/macos-icons/sources.json)。新增源文件后可在本目录用 XcodeGen 重新生成工程。

```sh
# 从仓库根目录运行
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcrun simctl list devices available
xcodebuild -project ipad_client/XingxunPad.xcodeproj -scheme XingxunPad \
  -destination 'platform=iOS Simulator,name=iPad Pro 11-inch (M5)' \
  -parallel-testing-enabled NO test

# 使用独立临时目录和随机回环端口联调，需要 Rust、Node.js 和 OpenSSL
cargo build --locked
sh ipad_client/Tools/smoke.sh
```

联调脚本只启动本机测试服务。它使用真实加密 API 检查错误密钥、跨块文件传输、命令执行、PTY 行列调整和流式回复。Docker CLI 和模型工作进程由临时脚本模拟，不需要真实容器或模型密钥。
