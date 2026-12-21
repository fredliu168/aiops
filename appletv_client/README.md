# 星巡影院 · Apple TV

原生 SwiftUI 客户端，支持 tvOS 17 及以上。用遥控器浏览海报、按类型筛选，在影片详情页查看简介和同类型影片，再选择播放原画或服务器转码版本。使用现有星巡服务的加密接口，无需在服务器安装独立的影视库服务。

![星巡影院在 tvOS 模拟器中的示例片库](Preview/Library.png)

## 在 Apple TV 上运行

1. 首次构建前在 `appletv_client` 目录执行 `./Tools/setup-vlc.sh`，下载并验证 TVVLCKit。然后用安装了 tvOS SDK 的 Xcode 打开 [XingxunTV.xcodeproj](XingxunTV.xcodeproj)，选择 XingxunTV 方案和一台 Apple TV 模拟器，按 ⌘R 运行。已包含工程文件，无需先安装依赖。
2. 安装到真机时，在 Signing & Capabilities 里选择自己的开发团队，按需更换 Bundle Identifier。选择已与 Xcode 配对的 Apple TV 运行。
3. 点击「连接服务器」，填写星巡 HTTPS 服务地址、64 位十六进制连接密钥及影片目录。可通过 Apple TV 的 iPhone 键盘输入长密钥。地址支持反向代理前缀，例如 `https://media.example.com/xingxun`。HTTP 只用于本机回环调试。请确保 Apple TV 能直接访问填写的地址，并在首次连接局域网时允许访问。
4. 影片目录相对于服务端 `FILE_ROOT`。填 `Movies` 扫描该目录及其子目录，留空则扫描整个工作区。优先选择专门的影片目录。连接信息保存在本机钥匙串。设置中既可以编辑当前片库，也可以「添加另一台服务器」并在同一页管理多个片库；「移除全部片库」会清除本机全部连接与缓存，但保留 NAS 上已同步的观影记录。
5. 扫描结果按服务器地址和影片目录缓存在本机的系统缓存目录，启动时先显示缓存。缓存完整且不超过 30 分钟时不会自动重扫；缓存缺失、未完成或过期时会在后台刷新，扫描过程中发现的影片会逐步显示。新增或替换文件后，可用右上角的刷新按钮立即重扫。无法读取的子目录会跳过并显示提示；扫描中断或失败时会保留当前已显示的结果和缓存，并在下次继续尝试。系统在存储紧张时可能清理缓存，之后会自动重新扫描。

## 多设备协同

升级后的星巡服务端可以把观影记录保存在 NAS 上。首次连接后 Apple TV 会显示「谁在观看？」：可以新建观影档案，也可以解锁已有档案；PIN 可选，仅用于区分家庭成员的记录。设置 PIN 后，在 Apple TV 上需要输入 PIN 才能切换档案。进入片库后，右上角的档案按钮可随时切换观影档案。每个档案的播放进度、收藏、稍后观看和最近观看相互独立。

Apple TV、iPhone 和 Mac 解锁同一个观影档案后即可协同：

- **进度、收藏和历史**：Apple TV 在播放时每 10 秒左右上报进度，播放结束会把影片移入最近观看；收藏和稍后观看变更立即同步。NAS 数据库按档案保存增量，并以 `revision` 让设备只拉取变化。网络暂时不可用不会阻塞本机播放，同步失败会在片库工具栏提示，恢复后会在后续同步周期重试。
- **iPhone 遥控与续播**：在[星巡运维手机版](../mobile_client/README.md)连接同一台服务器，打开「影院」标签并选择同一档案。页面每 2 秒刷新，列出在线的 Apple TV、正在播放的影片和进度，可暂停、继续、前后跳 10 秒、拖动进度和停止。下方的「继续观看」「我的收藏」来自 NAS；选择在线的 Apple TV 后点一部「继续观看」的影片，Apple TV 会从相同进度打开它。
- **Mac 播放**：在桌面端「系统设置 → 影院协同」选择档案后，用桌面文件管理打开的视频会读取该档案的 NAS 进度并从该位置开始；播放期间定期上报位置，关闭窗口或播放结束时上报最终进度。

遥控需要 Apple TV 的影院应用保持在前台（每 4 秒一次心跳，超过 15 秒没有心跳会显示离线）。指令只在 20 秒内有效，执行后会被确认；如果 Apple TV 当时不在当前片库或尚未扫描到影片，`open` 指令会在这段时间内重试，不会误切换到别的影片。

### 多服务器统一片库

在「影片库设置 → 添加另一台服务器」可以继续连接更多星巡服务器，每个服务器仍可指定自己的影片目录和 TMDB 令牌。Apple TV 分别扫描和缓存每个片库，然后合并成一个「全部影片」列表：显示去重优先使用 IMDb 编号，其次 TMDB 编号，再其次规范化片名/年份（剧集附加季集号），没有在线或本地元数据时回退到服务器来源地址与文件路径的哈希。同一部影片在多台服务器上只显示一次，并在播放时选择它有海报优先级的来源服务器。

收藏、播放进度和观看记录使用**文件级路径键**：服务器规范化地址的哈希加上相对文件路径的哈希。它不依赖 NFO 或 TMDB 匹配，因此 Apple TV、iPhone 和 Mac 对同一份文件的记录总是一致。代价是同一部影片在不同服务器上的两份副本会各自保留进度，文件被移动或改名后会按新文件重新开始记录。把文件放回相同路径即可恢复原来的记录。

**第一个连接的服务器**是观影协同中枢，档案令牌和同步数据都保存在它的数据库中；改变片库顺序或移除中枢后，需要在新的中枢上重新选择档案。多个片库之间不会复制视频文件，也不要求每台服务器都能互相访问。

### 协同数据与兼容性

- 档案令牌只保存在 Apple TV 的钥匙串，服务端只保存其 SHA-256 摘要；PIN 使用 Argon2 哈希保存，连续输错 5 次会锁定 60 秒。持有服务器连接密钥的人本就能访问全部文件，因此 PIN 用于区分记录而非作为强隔离；需要强隔离时请分别部署服务实例。
- 观影数据库位于服务端已有的 SQLite 数据库（默认 `FILE_ROOT/.api-ssh/playground.sqlite3`），随 NAS 数据卷持久化；备份方式与服务端文档一致。
- 旧版服务端不识别协同操作时，Apple TV 自动退回本机单服务器模式，不影响播放。升级服务端后首次选择档案时，会把升级前本机的收藏、稍后观看、观看记录和可续播进度迁移到 NAS；每个服务实例只被第一个选择的档案认领一次。迁移期间已有的本机记录会保留。
- 完整接口与字段见 [多设备协同协议](../docs/cinema-sync.md)。

### 服务器只能经 VPN 访问时

Apple TV 不能直接加入电脑上的 VPN。若服务只在 VPN 地址可达，例如 `https://10.144.144.5:7906`，而 Apple TV 与运行 VPN 的电脑在同一局域网，可在这台电脑上运行 TCP 中继，让 Apple TV 通过电脑的局域网地址访问：

```sh
node Tools/lan-relay.mjs 0.0.0.0 7906 10.144.144.5 7906
```

随后在 Apple TV 设置中把地址改为 `https://<电脑局域网 IP>:7906`，例如 `https://192.168.1.20:7906`。中继只转发 TCP，不终止 TLS，服务器证书不变，因此仍填写原服务器叶证书的 SHA-256 指纹。中继地址与证书中的 IP 不同，需要依靠该指纹接受证书。如要让中继随登录启动，可将上述命令配置为登录项或 LaunchAgent；电脑休眠或 VPN 断开时连接会失败。

### 使用 NAS 私有证书

默认留空「服务器证书指纹」，由系统验证 HTTPS 证书。若 NAS 使用私有证书，请从可信的管理端核对服务器叶证书的 SHA-256 指纹，可用 `openssl x509 -in server.crt -noout -fingerprint -sha256` 查看。只填入等号后的 64 位十六进制字符，可保留冒号。

设置指纹后，客户端仅接受该主机和端口上与指纹匹配的证书。更换证书后需重新核对并更新指纹。编辑草稿不会改动已保存的配置，连接成功后才会更新；只修改服务器地址时会保留已填写的密钥和指纹，方便切换到局域网中继地址。

## 浏览片库

- 右上角的放大镜可在当前片库离线搜索。用空格组合片名、路径、剧名、合集、演员、导演、年份、类型、简介或 IMDb 编号，各个词都要命中。搜索词不会发给在线服务。
- 在详情页点击「收藏」或「稍后观看」，再次点击即可移除。播放完成后会自动移出「稍后观看」，并保留收藏。「最近观看」包含已看完的影片，保留最近 200 条；「继续观看」只列出可续播的影片。清单按服务器地址与目录隔离，保存在本机，移除服务器时一并清除。
- 「最近添加」按片库首次发现时间显示最近 50 个文件，同一批次按文件修改时间排序。旧缓存以其保存时间作为初始值。系统清理片库缓存后首次发现时间会重建。
- 「剧集」按剧名归组，按季和集号排列，第 0 季显示为特别篇。「系列合集」优先采用 NFO、服务器或 TMDB 的合集名，也能合并「星海」「星海2」等带数字的续集。至少两部电影才显示合集。可从影片详情进入所属剧集或合集。

## 如何整理文件

```text
Movies/
  科幻/
    群星尽头 (2026).mp4
    群星尽头 (2026).nfo
    群星尽头 (2026)-poster.jpg
    群星尽头 (2026)-fanart.jpg
  悬疑/
    长夜灯塔 (2023)/
      长夜灯塔.mov
      movie.nfo
      poster.jpg
      fanart.jpg
  纪录片/
    海岸线/
      tvshow.nfo
      Season 01/
        海岸线.S01E01.m4v
```

- 识别 MP4、MOV、M4V 和 MKV。播放超过 10 GiB 的影片需要支持流式下载令牌的星巡服务。MKV 封面请使用同名海报、服务端缓存或 TMDB。
- 在影片库中选中海报会先进入影片详情，显示年份、类型、文件和简介信息；可以在详情页点击「播放」「继续播放」或「从头播放」。详情页下方会列出共享类型最多的其他影片，向下选中后进入该片详情，再选择播放。
- 自动跳过隐藏条目和符号链接。优先使用同名海报或 `-poster`，也会识别 `poster`、`folder`、`cover`、`fanart`、`backdrop`。建议海报使用竖版 JPEG，宽幅背景使用 16:9 的 JPEG。缺少海报时会尝试读取内嵌图片、提取视频帧，最后才显示片名占位。
- 支持同名 UTF-8 NFO、单片文件夹的 `movie.nfo` 和剧集的 `tvshow.nfo`。单个 NFO 上限 512 KiB，远程链接不会从 NFO 中自动加载。
- 类型由 NFO、目录和文件名标签自动合并，例如 `Action`、`Sci-Fi`、`[喜剧]`。一部影片可以出现在多个分类中。没有可用类型时归入「未分类」。剧集可用 `S01E02` 格式标注。

示例 NFO

```xml
<movie>
  <title>群星尽头</title>
  <year>2026</year>
  <rating>8.6</rating>
  <director>林舟</director>
  <actor><name>张晨</name></actor>
  <set><name>深空之旅</name></set>
  <genre>科幻</genre>
  <genre>冒险</genre>
  <plot>一支探险队在陌生星系中寻找回家的路。</plot>
</movie>
```

## 原画与转码

- 兼容的 MP4、MOV、M4V 默认用系统播放器。MKV、文件名带有 HEVC 或 DTS 等提示的影片和系统探测不兼容的文件默认使用 TVVLCKit 本地解封装、解码。两种原画模式均从 NAS 按需读取文件，不要求服务器安装 FFmpeg。
- 本地播放优先使用 VideoToolbox，具体能否硬解取决于设备和片源。DTS、TrueHD 默认由 VLC 在设备上解码；「音轨」菜单的「多声道直通」可请求把多声道比特流交给接收机（是否生效取决于硬件）。本地解码通过仅绑定回环地址的临时 HTTP 服务读取原始字节，每次最多预读下一块，复用最近四个 4 MiB 数据块。关闭播放器后会释放连接和缓存。
- 本地播放时按遥控器播放键暂停或继续。进度条获得焦点时左右跳转，连续操作会加大步长。向下可选音轨、内嵌或外挂字幕，以及可用的清晰度。切换清晰度会保留播放位置。
- 系统播放失败时尝试本地解码。本地解码失败或长时间无进展且 NAS 提供转码时，自动切到 HLS，优先选择不高于 480p 的档位。也可在「清晰度」中手动选择。转码需要服务器安装 ffprobe 和带 libx264、AAC 编码器的 FFmpeg。当前 HLS 仅含第一条音轨，转码后不含内嵌字幕，仍可显示外挂字幕。

### 自动跳过片头、片尾

设置页的「自动跳过已标记的片头片尾」默认开启。原画播放可识别片源中名称明确的章节，例如「片头曲」「片尾字幕」、Opening、End Credits。也可在单片 NFO 中用 `introstart`、`introend`、`creditsstart`、`creditsend` 标注秒数，或在下方服务器元数据中配置 `skips`。播放转码版本时，请提供时间标记，因为 HLS 分段不含原片章节。

片头默认从 0 秒开始，需要提供结束时间。片尾需要提供开始时间；若后面有彩蛋，请提供片尾结束时间，否则会按播完处理。手工标记优先，每段在同一次播放中只自动跳过一次，回退可以重看。没有标记和已识别章节时不会猜测跳转位置。

## 可选的在线匹配

在影片库设置填入自己的 [TMDB API Read Access Token](https://developer.themoviedb.org/docs/authentication-application)，即可按片名、年份和电影或剧集类型匹配，再按 TMDB 编号请求详情和演职员表，补全图片、简介、分类、评分、演员、导演和电影合集。留空时只读本地资料。在线查询不会发送服务器密钥或完整目录。片名会取自 NFO 或文件名，必要时包含剧名。若同名影片有多个版本，请在文件名中注明年份，或提供本地 NFO 和海报。匹配或联网失败时仍可使用本地资料。

匹配到的海报和宽幅背景会在后台自动下载，并缓存到服务端工作目录下的隐藏文件夹 `.xingxun/posters`。缓存按图片地址命名，同一服务器上的 Apple TV 共用；重新启动或重新扫描时会直接从 NAS 读取，不再重复向 TMDB 下载。图片只写入这个缓存目录，不改动影片所在目录。服务端不可写或图片超过 3 MiB 时仍会直接从 TMDB 加载。需要清理缓存时，可在服务器删除该隐藏文件夹。

也可以把其他来源的海报预先放入同一个缓存目录，命名为 `<影片路径的 SHA-256>.jpg`（例如影片路径为 `Multimedia/Movie/Film.mkv`，就保存为 `.xingxun/posters/` 下对应摘要加 `.jpg`）。客户端显示封面时会优先使用这份海报，无需 TMDB 令牌。

服务端可以在 `.xingxun/metadata.json` 中按影片路径补充资料。以下字段均可选，评分采用十分制，演职员使用姓名数组，时间单位为秒。

```json
{
  "version": 1,
  "movies": {
    "Multimedia/Movie/Film.mkv": {
      "title": "群星尽头",
      "overview": "远征队再次出发。",
      "genres": ["电影", "科幻"],
      "rating": 8.6,
      "directors": ["林舟"],
      "actors": ["张晨", "李星"],
      "collection": "深空之旅",
      "skips": {"introStart": 12, "introEnd": 70, "creditsStart": 5400, "creditsEnd": 5500}
    }
  }
}
```

每次扫描或刷新片库时会读取该文件；`title` 用于修订影片显示名称，`overview` 用于简介，`imdb` 用于字幕匹配，`genres` 与 NFO、目录标签和 TMDB 匹配得到的分类合并。名称、简介和分类只影响影片库显示，不会改动服务器上的影片文件。

图片和元数据来自 [TMDB](https://www.themoviedb.org/)。This product uses the TMDB API but is not endorsed or certified by TMDB. 使用及发布前请核对 [TMDB 授权与署名要求](https://developer.themoviedb.org/docs/faq)。

### 自动同步新增影片的分类和海报

`Tools/site-sync.mjs` 可以定时扫描服务端片库：发现 `.xingxun/metadata.json` 中还没有记录的新影片时，使用本地配置的站点账号搜索，把名称、简介、分类和 IMDb 编号写回该文件，把海报下载到 `.xingxun/posters`，并从 The Subtitle Database 查找中文字幕缓存到 `.xingxun/subtitles`。没有新影片时不会启动浏览器，但仍会检查缺少字幕缓存的影片。

运行前在 `Tools` 目录执行 `npm install`，并准备一个本地 JSON 配置文件（不要提交到仓库），字段包括 `siteBase`、`username`、`password`、`serverBase`、`keyFile`、`rootFolder`、`metadataPath`、`posterDir` 和 `chrome`；可选 `subtitleDir`、`subtitleStatePath`、`subtitleBase`。例如：

```sh
cd Tools
npm install
node site-sync.mjs --config "$HOME/Library/Application Support/Xingxun/site-sync.json"
```

需要系统已安装 Google Chrome。服务端使用私有 CA 时，启动前设置 `NODE_EXTRA_CA_CERTS` 指向服务端的 `rootCA.pem`。在 macOS 上可以用 LaunchAgent 每 5 分钟运行一次，这样新增影片扫描后会自动补齐名称、分类、海报和字幕。

## 自动字幕

播放影片时会自动寻找字幕，依次尝试：

1. 服务端隐藏缓存目录 `.xingxun/subtitles` 中这部影片之前下载的字幕。
2. 影片所在目录的同名外挂字幕，支持 SRT、ASS、SSA 和 WebVTT，例如 `电影.mkv` 对应的 `电影.srt`、`电影.zh.srt`、`电影.chs&eng.ass`。优先选择简体中文或中英双语版本。
3. 通过 [The Subtitle Database](https://thesubtitledb.org) 按 IMDb 编号、TMDB 编号、发布名和片名自动下载匹配字幕。逐种语言查询，优先中文和双语字幕；下载结果会转换为 WebVTT 并缓存到服务端 `.xingxun/subtitles`，之后直接从 NAS 读取。Mac 上的同步工具也会在后台提前为影片补上这份缓存。

字幕默认显示，可在播放器菜单的「字幕」中关闭或重新打开。在线查询只发送片名、年份、文件名、IMDb 和 TMDB 编号，不会发送服务器地址或连接密钥。没有网络、服务端不可写或找不到匹配时不会显示字幕，也不影响播放。本地解码时，可在「字幕」菜单改选内嵌轨道，避免内嵌和外挂字幕同时显示。

## HDR、多声道与播放诊断（P3）

- **HDR10 / Dolby Vision**：服务端在首次探测响应中附带 `x-video-*`、`x-audio-*` 头。对于 MP4/MOV/M4V 且音轨可被系统播放器解码的 HDR10、HDR10+、HLG、Dolby Vision 文件，优先使用系统播放器直通，不再仅因文件名带 HEVC、H265 或 Dolby Vision 就改用本地解码；DTS、TrueHD 等音轨仍交给本地解码。容器探测接受 `dvh1`/`dvhe` 的 Dolby Vision 样本，其他不兼容格式继续走原有的容器探测与回退流程。
  - 真正的 HDR/DV 输出取决于 tvOS 设置中的「匹配内容」（匹配动态范围 / 匹配帧率）、电视与接收机能力，应用不会伪造电视不支持的能力。MKV 继续使用本地解码或 HLS 转码；服务端转码对 HDR10/HLG 的 SDR 色调映射取决于其 FFmpeg 是否带 zscale/tonemap，Dolby Vision Profile 5 等没有兼容基础层的片源会退回 SDR，效果因片源和设备而异。
- **多声道音频**：系统直连与 HLS 由 AVPlayer 输出多声道（E-AC-3/Atmos 取决于片源、tvOS 与接收机）。本地解码的「音轨」菜单新增「多声道直通」（默认尝试开启，`cinema.audioPassthrough` 持久化），打开后调用 `VLCAudio.passthrough` 请求源码直通；硬件或接收机不支持时 VLC 继续自行解码。音轨选择菜单保持不变。
- **字幕样式与时间**：两个播放器的菜单都有「字幕样式」（大小 小/标准/大/特大 = 30/38/48/62 pt，颜色 白/黄/青/绿/橙，位置 低/中/高/顶部）和「字幕时间」（±0.1 / ±0.5 / ±1 秒，可重置，正数表示字幕延后）。设置分别持久化在 `cinema.subtitleSize`、`cinema.subtitleColor`、`cinema.subtitlePosition`、`cinema.subtitleDelay`，调整立即生效。自绘的外挂/在线 WebVTT 字幕（`SubtitleOverlay`）完整支持这些设置；本地 VLC 的内嵌字幕会通过 `currentVideoSubTitleDelay` 应用时间偏移，但字体、颜色、位置由 VLC 渲染器控制，无法保证与自绘样式一致。系统播放器没有内嵌文本字幕菜单，外挂字幕仍由同一自绘层渲染。
- **播放信息（实时诊断）**：播放器菜单或本地控制栏的「播放信息」开关（`cinema.showStats`，默认关闭）在左上角显示一层不接收焦点、不拦截遥控器的信息浮层，约每秒刷新：
  - 当前模式（原画 · 系统 / 原画 · 本地解码 / 转码 720p）与视频编码、位深、像素格式、HDR 格式、分辨率；服务端未提供这些信息时系统播放显示「系统播放器」。
  - 视频码率：原画为探测到的 `x-video-bitrate`，转码为当前档位的目标上限（240p 400 / 360p 750 / 480p 1200 / 720p 2400 / 1080p 4500 / 1440p 8000 kbps），未知时显示「未知」。
  - 实时网络速度：对当前播放流最近约 4 秒实际读取的字节数做滑动窗口统计，显示 Mbps 或 KB/s，短时间没有读取时显示「—」；系统直连、HLS 转码与本地 VLC 共用同一遥测。
  - 缓冲状态：系统播放显示 播放中 / 缓冲中 / 已暂停 与根据 `loadedTimeRanges` 计算的前方已缓冲秒数；本地解码只显示播放状态与 VLC 的缓冲中 / 已就绪，不虚构提前秒数。
  - 源音频编码、声道数与声道布局。
- SMB / WebDAV 外部片库等其余 P3 能力见[影音体验文档](../docs/cinema-experience.md)。

## 开发

使用 Swift、SwiftUI、AVKit、CryptoKit 和 [TVVLCKit 3.7.3](https://code.videolan.org/videolan/VLCKit)。[安装脚本](Tools/setup-vlc.sh)从 VideoLAN 下载官方动态框架，核对 SHA-256 后解压到 Git 忽略的 `.build` 目录。清理该目录后需重新运行脚本。[许可文本](Resources/TVVLCKit-LICENSE.txt)随应用打包。

`Tests/Fixtures/tracks.mkv` 为 FFmpeg 生成的 9 秒测试片，含色块图形、静音 DTS 和 TrueHD 音轨、一条 SubRip 字幕及片头、正片、片尾章节，仅打包进测试目标。

工程清单在 [project.yml](project.yml)，新增文件后可用 XcodeGen 重新生成工程，并同步提交工程文件。可从 Xcode 用 ⌘U 运行测试，或指定本机可用的模拟器。

```sh
./Tools/setup-vlc.sh
xcodegen generate
xcodebuild -project XingxunTV.xcodeproj -scheme XingxunTV \
  -destination 'platform=tvOS Simulator,name=Apple TV 4K (3rd generation) (at 1080p)' test
```
