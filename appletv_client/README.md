# 星巡影院 · Apple TV

原生 SwiftUI 客户端，支持 tvOS 17 及以上。用遥控器浏览海报、按类型筛选，在影片详情页查看简介和同类型影片，再选择由系统播放器直接播放远端文件。使用现有星巡服务的加密接口，无需在服务器安装独立的影视库服务。

![星巡影院在 tvOS 模拟器中的示例片库](Preview/Library.png)

## 在 Apple TV 上运行

1. 用安装了 tvOS SDK 的 Xcode 打开 [XingxunTV.xcodeproj](XingxunTV.xcodeproj)，选择 XingxunTV 方案和一台 Apple TV 模拟器，按 ⌘R 运行。已包含工程文件，无需先安装依赖。
2. 安装到真机时，在 Signing & Capabilities 里选择自己的开发团队，按需更换 Bundle Identifier。选择已与 Xcode 配对的 Apple TV 运行。
3. 点击「连接服务器」，填写星巡 HTTPS 服务地址、64 位十六进制连接密钥及影片目录。可通过 Apple TV 的 iPhone 键盘输入长密钥。地址支持反向代理前缀，例如 `https://media.example.com/xingxun`。HTTP 只用于本机回环调试。请确保 Apple TV 能直接访问填写的地址，并在首次连接局域网时允许访问。
4. 影片目录相对于服务端 `FILE_ROOT`。填 `Movies` 扫描该目录及其子目录，留空则扫描整个工作区。优先选择专门的影片目录。连接信息保存在本机钥匙串。设置中的「移除服务器」会清除当前连接、缓存的影片目录和该片库在本机的观看进度。
5. 扫描结果按服务器地址和影片目录缓存在本机的系统缓存目录，启动时先显示缓存。缓存完整且不超过 30 分钟时不会自动重扫；缓存缺失、未完成或过期时会在后台刷新，扫描过程中发现的影片会逐步显示。新增或替换文件后，可用右上角的刷新按钮立即重扫。无法读取的子目录会跳过并显示提示；扫描中断或失败时会保留当前已显示的结果和缓存，并在下次继续尝试。系统在存储紧张时可能清理缓存，之后会自动重新扫描。

### 服务器只能经 VPN 访问时

Apple TV 不能直接加入电脑上的 VPN。若服务只在 VPN 地址可达，例如 `https://10.144.144.5:7906`，而 Apple TV 与运行 VPN 的电脑在同一局域网，可在这台电脑上运行 TCP 中继，让 Apple TV 通过电脑的局域网地址访问：

```sh
node Tools/lan-relay.mjs 0.0.0.0 7906 10.144.144.5 7906
```

随后在 Apple TV 设置中把地址改为 `https://<电脑局域网 IP>:7906`，例如 `https://192.168.1.20:7906`。中继只转发 TCP，不终止 TLS，服务器证书不变，因此仍填写原服务器叶证书的 SHA-256 指纹。中继地址与证书中的 IP 不同，需要依靠该指纹接受证书。如要让中继随登录启动，可将上述命令配置为登录项或 LaunchAgent；电脑休眠或 VPN 断开时连接会失败。

### 使用 NAS 私有证书

默认留空「服务器证书指纹」，由系统验证 HTTPS 证书。若 NAS 使用私有证书，请从可信的管理端核对服务器叶证书的 SHA-256 指纹，可用 `openssl x509 -in server.crt -noout -fingerprint -sha256` 查看。只填入等号后的 64 位十六进制字符，可保留冒号。

设置指纹后，客户端仅接受该主机和端口上与指纹匹配的证书。更换证书后需重新核对并更新指纹。编辑草稿不会改动已保存的配置，连接成功后才会更新；只修改服务器地址时会保留已填写的密钥和指纹，方便切换到局域网中继地址。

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

- 识别 MP4、MOV、M4V 和 MKV。MP4、MOV、M4V 默认读取原画；如果原画使用设备无法直接播放的编码（例如 HEVC 的 `hev1` 标记或 DTS 音轨），且服务端返回转码信息，会自动切换到服务端转码并显示在「清晰度」菜单中。服务端返回转码信息时，其他 MP4、MOV、M4V 也可以在「清晰度」菜单中手动切换档位。MKV 由服务端按需转码为 HLS，需要带 libx264、AAC 编码器的 FFmpeg 和 ffprobe，默认选择不高于 480p 的档位，可在播放器的「清晰度」菜单中切换。MKV 没有内嵌海报或视频帧预览，请提供同名海报或通过 TMDB 在线匹配。支持进度拖动、暂停、继续观看和从头播放。超过 10 GiB 的影片需要支持流式下载令牌的新版星巡服务。
- 在影片库中选中海报会先进入影片详情，显示年份、类型、文件和简介信息；可以在详情页点击「播放」「继续播放」或「从头播放」。详情页下方会列出共享类型最多的其他影片，向下选中即可直接播放该片；有观看进度时从上次位置继续。
- 自动跳过隐藏条目和符号链接。优先使用同名海报或 `-poster`，也会识别 `poster`、`folder`、`cover`、`fanart`、`backdrop`。建议海报使用竖版 JPEG，宽幅背景使用 16:9 的 JPEG。缺少海报时会尝试读取内嵌图片、提取视频帧，最后才显示片名占位。
- 支持同名 UTF-8 NFO、单片文件夹的 `movie.nfo` 和剧集的 `tvshow.nfo`。单个 NFO 上限 512 KiB，远程链接不会从 NFO 中自动加载。
- 类型由 NFO、目录和文件名标签自动合并，例如 `Action`、`Sci-Fi`、`[喜剧]`。一部影片可以出现在多个分类中。没有可用类型时归入「未分类」。剧集可用 `S01E02` 格式标注。

示例 NFO

```xml
<movie>
  <title>群星尽头</title>
  <year>2026</year>
  <genre>科幻</genre>
  <genre>冒险</genre>
  <plot>一支探险队在陌生星系中寻找回家的路。</plot>
</movie>
```

## 可选的在线匹配

在影片库设置填入自己的 [TMDB API Read Access Token](https://developer.themoviedb.org/docs/authentication-application)，即可按片名、年份和电影或剧集类型补全图片、简介与分类。留空时只读本地资料。在线查询不会发送服务器密钥或完整目录。片名会取自 NFO 或文件名，必要时包含剧名。若同名影片有多个版本，请在文件名中注明年份，或提供本地 NFO 和海报。匹配或联网失败时仍可使用本地资料。

匹配到的海报和宽幅背景会在后台自动下载，并缓存到服务端工作目录下的隐藏文件夹 `.xingxun/posters`。缓存按图片地址命名，同一服务器上的 Apple TV 共用；重新启动或重新扫描时会直接从 NAS 读取，不再重复向 TMDB 下载。图片只写入这个缓存目录，不改动影片所在目录。服务端不可写或图片超过 3 MiB 时仍会直接从 TMDB 加载。需要清理缓存时，可在服务器删除该隐藏文件夹。

也可以把其他来源的海报预先放入同一个缓存目录，命名为 `<影片路径的 SHA-256>.jpg`（例如影片路径为 `Multimedia/Movie/Film.mkv`，就保存为 `.xingxun/posters/` 下对应摘要加 `.jpg`）。客户端显示封面时会优先使用这份海报，无需 TMDB 令牌。

影片名称、简介、分类和 IMDb 编号同样可以从服务端缓存补充：在 `.xingxun/metadata.json` 中按影片路径写入 `title`、`overview`、`genres` 和 `imdb`，例如：

```json
{"version":1,"movies":{"Multimedia/Movie/Film.mkv":{"title":"星际穿越 Interstellar","overview":"一支探险队穿越虫洞寻找新家园。","genres":["电影","剧情","科幻"],"imdb":"tt0816692"}}}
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

字幕默认显示，可在播放器菜单的「字幕」中关闭或重新打开。在线查询只发送片名、年份、文件名、IMDb 和 TMDB 编号，不会发送服务器地址或连接密钥。没有网络、服务端不可写或找不到匹配时不会显示字幕，也不影响播放。MKV 内嵌字幕暂不读取；需要字幕时请使用同名外挂字幕或在线下载。

## 开发

使用 Swift、SwiftUI、AVKit 和 CryptoKit。工程清单在 [project.yml](project.yml)，新增文件后可用 XcodeGen 重新生成工程，并同步提交工程文件。可从 Xcode 用 ⌘U 运行测试，或指定本机可用的模拟器。

```sh
xcodegen generate
xcodebuild -project XingxunTV.xcodeproj -scheme XingxunTV \
  -destination 'platform=tvOS Simulator,name=Apple TV 4K (3rd generation) (at 1080p)' test
```
