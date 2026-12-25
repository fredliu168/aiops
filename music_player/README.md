# 星巡音乐

独立的 Rust 桌面播放器。可直接播放本地文件，也可以把星巡 AIOps 工作目录中的音乐加入同一个歌单。首次打开有两首可移除的原创试听曲《晨光》和《夜航》，来自[仓库已有的音乐素材](../desktop_client/assets/music/sources.json)。

## 启动

在仓库根目录使用支持 Rust 2024 的稳定版工具链。macOS 需要 Xcode Command Line Tools。

```sh
cargo run --locked --manifest-path music_player/Cargo.toml
```

在 macOS 上生成当前架构的本机应用并打开它。

```sh
./music_player/package-macos.sh
open dist/星巡音乐.app
```

打包脚本使用本地临时签名，未做 Apple 公证。播放器通过 tao 和 wry 使用系统窗口和 WebView，界面、图标和试听曲编译进可执行文件。播放、解码、媒体扫描、远程请求和曲库管理由 Rust 完成。运行时无需 Node.js 或单独启动本地 Web 服务。

## 添加和播放

- **本地音乐**。将文件或文件夹拖入窗口，或点「添加音乐」选择文件、文件夹。自动递归扫描子目录，按文件路径去重。支持 MP3、FLAC、WAV、AAC、M4A、Ogg Vorbis、AIFF 等格式，实际支持取决于音频编码。
- **AIOps 音乐**。点右上角「连接 AIOps」，填写星巡服务根地址和 64 位十六进制连接密钥，地址末尾无需加 `/v1`。选择工作目录中的文件，也可整目录添加含子目录的歌曲。异地访问请使用 HTTPS。可按[本机快速上手](../README.md#本机快速上手)启动测试服务，将音频放在 `FILE_ROOT` 中。
- **播放**。点歌曲名或序号，或双击所在行。空格键播放或暂停，左右方向键跳转 5 秒。可切换顺序、随机、列表循环和单曲循环。点右下角队列图标查看或移除队列中的歌曲。
- **整理曲库**。可按歌名、歌手和专辑搜索，点表头排序。点击爱心收藏，右键歌曲或点击行末的更多按钮管理歌单。移出曲库只更新索引，原文件保留。
- **歌词**。本地音频文件旁放置同名 `.lrc` 文件，在播放栏点「词」。支持 UTF-8 和 GBK。带时间标签的歌词随播放滚动，可点击跳转。

## 连接与存储

播放器使用已有的 `/v1/challenge` 和 `/v1/call` 接口。通过 `page` 分页列目录，播放时通过 `range` 以 4 MiB 为单位读取当前歌曲。文件完整缓存到临时目录后开始播放，再更新标签和时长。切换歌曲或正常退出时释放缓存。首次播放大文件需要等待，可点击播放栏中央的加载按钮取消。仅提供远程桌面的 Windows 服务端没有文件接口。

本机曲库保存路径、标签、最近播放、收藏、歌单、队列、外观、音量和服务地址。macOS 文件位置为 `~/Library/Application Support/com.xingxun.music/library.json`。连接密钥只保留在运行内存中，重启后需重新连接。断开连接不会移除已添加的远程条目。

## 验证

```sh
cd music_player
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
```

需要联调时先在仓库根目录构建当前星巡服务端。下列测试会启动一个使用临时密钥、临时文件目录和随机回环端口的实例，检查分页、中文文件名和跨块读取，无需已有服务器账号。

```sh
cargo build --locked
cargo test --locked --manifest-path music_player/Cargo.toml --test aiops -- --ignored
```

界面图标来自 [Tabler Icons](ui/tabler-LICENSE) 3.34.1。应用标志和两张横幅由 ImageGen 生成。
