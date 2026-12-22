# 远程桌面画面压缩

Linux 和 macOS 原生桌面优先使用 H.264，编码器或解码器不可用时回退 JPEG。Linux 使用内置的 OpenH264 软件编码，macOS 使用 VideoToolbox。Windows 原生桌面仍使用 JPEG。

## 方案对比

| 候选 | 优势 | 不足 | 结论 |
| --- | --- | --- | --- |
| H.264 / AVC | 帧间预测和硬件编解码成熟，延迟低；VideoToolbox 在 macOS 上硬件编码 | 比 HEVC/AV1 压缩率略低 | **采用** |
| HEVC / H.265 | 同为 Apple 硬件编码，通常再省约 20–40% 码率 | Windows/Linux 的硬件解码覆盖和许可更复杂，Flutter 桌面缺少可靠通用解码器 | 不采用 |
| AV1 | 压缩率最高，屏幕内容工具丰富 | 硬件编码未普及，软件编码延迟和 CPU 开销大；缺少现成的跨平台 Flutter 解码 | 不采用 |
| VP9 | 浏览器生态成熟 | macOS 没有硬件编码，实时软件编码成本高 | 不采用 |
| JPEG 全帧（原方案） | Flutter 内置解码，编码快 | 没有帧间预测，小变化也发送整帧 | 作为回退 |
| 分块差分 JPEG | 静态桌面可只发变化块，无需新解码器 | 滚动和视频仍要发大量分块，客户端需维护合成状态 | 不如此次的 H.264 通用 |

离线对比（`docs/images/desktop-client.png`，仅用于量级参考）：它缩到 1440×834 后，JPEG quality 62 约 91 KB；同一帧经本次的 VideoToolbox 编码器得到约 57 KB 的 IDR 帧，随后三个内容不变的 P 帧分别只有约 1.8 KB、0.5 KB 和 0.3 KB。WebP quality 75 约 55 KB，仍没有帧间预测。H.264 真正的收益来自后续的 P 帧；桌面交互通常只产生很小的差量数据，而全屏滚动或视频也会远小于逐帧 JPEG。

## 自动选择与回退

1. 客户端先尝试创建原生 H.264 解码纹理。创建失败时不带 `codec` 请求票据，服务端继续使用 JPEG。
2. 可用时，`linuxdesktop` 或 `macdesktop` 票据请求携带 `codec: "h264"`，服务端在票据响应中确认编码。Linux 的 WebSocket 路径为 `/v1/linux-desktop`，子协议为 `linuxdesktop.aesgcm.v1`。
3. 不识别 `codec` 字段的旧版 Mac 服务端会忽略它且响应不确认 `h264`，客户端随即释放解码器并用 JPEG。
4. OpenH264 无法编码首帧或 VideoToolbox 初始化失败时，`hello` 会报告 `codec: "jpeg"`，客户端同样释放解码器后继续 JPEG。
5. 协商成功后，H.264 访问单元使用帧类型 `4`：[4][u32 序号][u32 宽][u32 高][Annex-B 数据]。解码器落后时会丢弃增量帧，并通过 `{"t":"keyframe"}` 请求下一帧 IDR。

H.264 使用实时模式（禁止 B 帧重排），按目标帧率设置约 3 秒的关键帧间隔。首帧和按需请求都会强制关键帧。目标码率约为 `宽 × 高 × 帧率 × 0.1` 比特/秒，并限制在 400 kbps–8 Mbps。客户端用 `simutil_h264` 在 macOS 使用 VideoToolbox、Windows 使用 Media Foundation、Linux 使用 FFmpeg 解码到 Flutter 纹理。

Linux 通过 XDamage 跟踪桌面变化，静止时仍响应关键帧请求。编码器受码率限制跳帧时，会在下一个采集周期重试，以便发送最后一次画面变化。网络拥塞时，服务端在采集前等待发送队列腾出空间，保证已编码的参考帧按序送达。
