# 星巡影院 · Apple TV

原生 SwiftUI 客户端，支持 tvOS 17 及以上。用遥控器浏览海报、按类型筛选，选择影片后由系统播放器直接播放远端文件。使用现有星巡服务的加密接口，无需在服务器安装独立的影视库服务。

![星巡影院在 tvOS 模拟器中的示例片库](Preview/Library.png)

## 在 Apple TV 上运行

1. 用安装了 tvOS SDK 的 Xcode 打开 [XingxunTV.xcodeproj](XingxunTV.xcodeproj)，选择 XingxunTV 方案和一台 Apple TV 模拟器，按 ⌘R 运行。已包含工程文件，无需先安装依赖。
2. 安装到真机时，在 Signing & Capabilities 里选择自己的开发团队，按需更换 Bundle Identifier。选择已与 Xcode 配对的 Apple TV 运行。
3. 点击「连接服务器」，填写星巡 HTTPS 服务地址、64 位十六进制连接密钥及影片目录。可通过 Apple TV 的 iPhone 键盘输入长密钥。地址支持反向代理前缀，例如 `https://media.example.com/xingxun`。HTTP 只用于本机回环调试，真机应使用证书可信的 HTTPS 服务。
4. 影片目录相对于服务端 `FILE_ROOT`。填 `Movies` 扫描该目录及其子目录，留空则扫描整个工作区。优先选择专门的影片目录。连接信息保存在本机钥匙串。设置中的「移除服务器」会清除当前连接和该片库在本机的观看进度。
5. 应用启动时会自动扫描，回到前台时如距上次扫描超过 60 秒也会刷新。新增或替换文件后，可用右上角的刷新按钮立即重扫。无法读取的子目录会跳过并显示提示。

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

- 识别 MP4、MOV 和 M4V，实际音视频编码须由设备的 AVPlayer 支持。支持进度拖动、暂停、继续观看和从头播放。超过 10 GiB 的影片需要支持流式下载令牌的新版星巡服务。当前播放原画，未接入服务端转码。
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

图片和元数据来自 [TMDB](https://www.themoviedb.org/)。This product uses the TMDB API but is not endorsed or certified by TMDB. 使用及发布前请核对 [TMDB 授权与署名要求](https://developer.themoviedb.org/docs/faq)。

## 开发

使用 Swift、SwiftUI、AVKit 和 CryptoKit。工程清单在 [project.yml](project.yml)，新增文件后可用 XcodeGen 重新生成工程，并同步提交工程文件。可从 Xcode 用 ⌘U 运行测试，或指定本机可用的模拟器。

```sh
xcodegen generate
xcodebuild -project XingxunTV.xcodeproj -scheme XingxunTV \
  -destination 'platform=tvOS Simulator,name=Apple TV 4K (3rd generation) (at 1080p)' test
```
