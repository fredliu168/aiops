# 星巡影院 · 影音体验与外部片库（P3）

[返回项目首页](../README.md) · [Apple TV 使用说明](../appletv_client/README.md) · [服务端部署](server.md) · [多设备协同协议](cinema-sync.md)

P3 在现有 Apple TV 影院播放链路和 NAS 服务端上增强五类能力：HDR/Dolby Vision、兼容多声道音频、字幕样式与时间轴、实时播放诊断，以及通过 SMB/WebDAV 接入外部片库。P2 的观影档案、进度同步和手机遥控保持不变。

## 1. HDR10、Dolby Vision 与音视频探测

服务端在视频文件的首次探测响应中附带扩展的 `x-video-*`、`x-audio-*` 头部（均是 ASCII 可安全放入 HTTP 头的值）：

| 响应头 | 示例 | 含义 |
| --- | --- | --- |
| `x-video-codec` | `hevc` / `h264` / `av1` | 第一视频流编码 |
| `x-video-bitrate` | `28450000` | 视频流或容器总码率（bit/s），未知时不发 |
| `x-video-pix-fmt` | `yuv420p10le` | 像素格式 |
| `x-video-bit-depth` | `10` | 位深 |
| `x-video-color-primaries` | `bt2020` | 色彩原色 |
| `x-video-color-transfer` | `smpte2084` | 传递特性（PQ / HLG / SDR） |
| `x-video-hdr` | `dolby-vision` / `hdr10` / `hdr10+` / `hlg` / `sdr` | 识别到的 HDR 格式 |
| `x-video-dovi-profile` | `5` | Dolby Vision profile，仅在检测到时出现 |
| `x-audio-codec` | `eac3` / `dts` / `truehd` / `aac` | 第一条音频流编码 |
| `x-audio-channels` | `6` | 声道数 |
| `x-audio-layout` | `5.1(side)` | 声道布局（仅 ASCII） |
| `x-audio-bitrate` | `640000` | 音频码率（bit/s），未知时不发 |
| `x-audio-track-count` | `3` | 音频流数量 |
| `x-video-tonemap` | `1` | 本次转码会对 HDR 源做 SDR 色调映射 |

- Apple TV 解析这些头部后，对 **MP4/MOV/M4V 且音轨能被系统播放器兼容** 的 HDR10/Dolby Vision 文件优先使用系统播放器直通，不再仅因文件名包含 `HEVC`、`H265` 或 `Dolby Vision` 就退回本地解码。系统播放器会按 tvOS 的“匹配内容”和显示设备能力输出 HDR/DV；不兼容的样本格式仍由现有探测与回退流程处理。
- 对 H.264/HEVC 等系统播放器不兼容的容器（尤其是 MKV）继续使用本地解码或服务端转码。服务端转码遇到 HDR10/HLG 时，如果 FFmpeg 提供 zscale 与 tonemap，会先转换到 BT.709 SDR；否则保留现有 8-bit SDR 输出。Dolby Vision 的 Profile 5 等没有兼容基础层的片源会退到 SDR 转码；具体效果取决于 ffmpeg 构建和电视/接收机能力。
- 需要用户在 Apple TV 设置中允许“匹配动态范围/匹配帧率”，并连接支持相应格式的电视。应用不会伪造电视不支持的能力。

## 2. 多声道音频

- 直接播放和系统 HLS 播放由 AVPlayer 输出多声道（包括 E-AC-3/Atmos，取决于片源、tvOS 和接收机）。
- 服务端转码从固定立体声改为按源音轨保留声道：单声道保持 1 声道、立体声保持 2 声道，5.1 及以上最多保留 6 声道（5.1），AAC-LC 32 kHz；目标码率约为 64 kbps（单声道）/ 96 kbps（立体声）/ 320 kbps（5.1）。视频 HLS 转码仍只包含第一条音频轨。
- 本地 TVVLCKit 解码增加“多声道直通”开关（默认尝试开启）：调用 `VLCAudio.passthrough`，设备/接收机支持时输出多声道比特流；不支持时继续由 VLC 解码。音轨菜单保持可选。
- 播放诊断显示当前源音频编码、声道数和布局。

## 3. 字幕样式与时间轴

播放器中的字幕菜单提供并持久化以下设置（`@AppStorage`，下次播放沿用）：

- **大小**：小 / 标准 / 大 / 特大（30 / 38 / 48 / 62 pt）。
- **颜色**：白 / 黄 / 青 / 绿 / 橙。
- **位置**：低 / 中 / 高 / 顶部，对应字幕底部安全距离。
- **时间**：可 ±0.1 秒、±0.5 秒、±1 秒微调并重置；正数表示字幕延后出现。调整会立即应用，设置中显示当前偏移量。

Apple TV 应用自绘的外挂/在线 WebVTT 字幕（`SubtitleOverlay`）完整支持以上设置。本地 VLC 解码选择内嵌字幕时，时间偏移会通过 `currentVideoSubTitleDelay` 应用；嵌入字幕的字体/颜色/位置由 VLC 字幕渲染器控制，无法保证与自绘样式完全一致。系统播放器的外挂字幕仍由同一自绘层渲染；系统播放器没有内嵌文本字幕菜单。

## 4. 实时播放诊断

播放时可在播放器菜单/本地控制栏打开“播放信息”浮层（默认关闭，`cinema.showStats` 持久化）。每约 1 秒刷新，显示：

- 视频编码、位深/像素格式、HDR 格式、分辨率；本地播放信息不可用时显示“系统播放器”。
- 视频码率：原画显示探测到的视频码率；转码显示当前档位的目标上限；无法获取时显示“未知”。
- 实时网络速度：对当前播放流最近的网络读取字节数做滑动窗口统计（Mbps/MB/s）；本地 VLC 和系统直连/转码都使用同一遥测。短时间无数据时显示“—”。
- 缓冲状态：系统播放器显示播放状态（播放中 / 缓冲中 / 已暂停）和前方已缓冲秒数；本地解码显示播放状态及是否仍在缓冲（基于现有 `buffering` 状态，不提供精确提前秒数）。
- 当前播放模式（原画·系统 / 原画·本地解码 / 转码 720p）与音频编码、声道数。
- 浮层不接收焦点、不阻挡遥控器操作。

## 5. SMB / WebDAV 外部片库

外部协议接入由星巡服务端作为网关完成：Apple TV 仍然只连接星巡服务，不需要在 tvOS 上安装 SMB/WebDAV 客户端库，也不需要在局域网暴露额外端口。服务端新增加密操作 `{"op":"external","request":{"action":"…"}}`，所有外部片库配置由持有连接密钥的客户端管理。

### 外部片库配置

- 支持的协议：`webdav`（HTTP/HTTPS，Basic/无认证）、`smb`（SMB 2/3，用户名/密码或来宾）。
- 一个服务端最多 16 个外部片库。每个片库有 `id`、显示名称 `name`、`protocol`、`url`、可选的分享内根目录 `root`、`username` 和 `has_password`。
- 密码只保存在服务端 SQLite 中，使用服务器密钥派生出的 AES-256-GCM 密钥加密；接口不会返回密码。没有密码字段的更新会保留旧密码，传空字符串会清除。
- `url` 不包含用户信息、查询或片段。WebDAV 地址形如 `https://nas.example.com/dav`；SMB 地址形如 `smb://nas.local/share`（`root` 为分享内相对目录）。`root` 不能是绝对路径或包含 `..`。
- 凭据不会进入日志。外部片库与本地片库一样受连接密钥保护；该密钥本身等同于服务器管理权限。

### 操作

| action | 请求 | 响应 |
| --- | --- | --- |
| `list_sources` | `{}` | `{sources: [ExternalSource]}` |
| `save_source` | `{id?, name, protocol, url, username?, password?, root?}` | `{source: ExternalSource}` |
| `delete_source` | `{id}` | `{deleted: true}` |
| `page` | `{id, path?, after?, limit?}` | `{entries: [{name, kind, bytes?, modified?}], next?}` |
| `stat` | `{id, path}` | `{total, modified?, version}` |
| `read` | `{id, path, offset?, limit?}` | `{data, offset, bytes, total, version}` |

- `ExternalSource`：`{id, name, protocol, url, root, username, has_password, created_at, updated_at}`。
- `page` 每页最多 100 项，按名称排序；不返回点开头的隐藏项；`next` 是下一页的游标。`path` 相对 `root`，空或 `.` 表示根目录。`kind` 为 `file` 或 `dir`。
- `read` 返回标准 base64，默认 4 MiB、最多 8 MiB；`offset` 必须为非负，超过文件大小返回空数据。`total` 为完整文件大小，`version` 是可用于判断文件是否变化的稳定字符串。`stat` 和 `read` 都只接受普通文件。
- 失败时返回现有形式的 `{"error":"可读说明"}`；错误信息不包含密码或凭据。

### Apple TV 集成

- 在「影片库设置」增加“SMB / WebDAV 片库”管理入口：列出服务器上的外部片库，新增、编辑、删除。新增后刷新统一片库。
- Apple TV 为每个外部片库创建作用域化的读取客户端；扫描沿用 `MovieScanner` 的目录分页、NFO、海报、类型识别和缓存逻辑。外部目录与本地目录一起参与多服务器统一片库和去重；播放时使用对应作用域的读取流。
- 外部片库文件通过加密的 `read` 分块读取，每次最多 4 MiB；支持系统播放器直连 MP4/MOV/M4V 以及本地 TVVLCKit 解码 MKV。由于服务端转码器需要可 seek 的本地文件描述符，外部片库暂不提供服务端 HLS 转码；遇到系统与本地解码均不支持的编码时保持可读的错误提示。
- 外部片库不写入服务端 `xingxun` 海报/字幕缓存；在线获取的海报与字幕仍可本次显示，但不缓存回外部服务器。
- 外部片库的播放进度与收藏使用与本地文件相同的路径归一化键规则，来源 ID 由外部片库 ID 派生；在同一服务端、同一档案内保持稳定。Mac 端目前不接入外部片库。

## 验证

```sh
cargo build --locked
cargo test --locked
node tests/cinema.mjs
node tests/external.mjs
xcodebuild -project XingxunTV.xcodeproj -scheme XingxunTV \
  -destination 'platform=tvOS Simulator,name=Apple TV 4K (3rd generation) (at 1080p)' test \
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
```

外部片库的 WebDAV 路径与 SMB 配置解析有自动化测试；SMB 实际文件访问需要一台可用的 SMB 2/3 服务器做人工验收。HDR 色调映射依赖服务端 FFmpeg 是否包含 zscale/tonemap；Apple TV 的 HDR/Dolby Vision 直通效果取决于电视、接收机与系统“匹配内容”设置。
