# 星巡影院 · 多设备协同协议

[返回项目首页](../README.md) · [Apple TV 使用说明](../appletv_client/README.md) · [服务端部署](server.md)

Apple TV、iPhone 和 Mac 共用 NAS 上的星巡服务作为观影协调端。服务端只保存观影档案、播放进度、收藏与稍后观看清单、设备在线状态和短期遥控指令；影片文件仍由各自的片库服务器提供，不需要上传到协调端。

所有请求继续走现有的加密 `/v1/call` 接口，外层形状为：

```json
{
  "op": "cinema",
  "request": {"action": "sync", "token": "…"}
}
```

因此不需要为影院功能另开端口或反向代理路径，也不需要设置新的密钥。设备仍使用原来的服务器地址和 64 位连接密钥。

## 数据模型

- **观影档案（Profile）** 属于一个星巡实例。每个档案独立保存进度、收藏、稍后观看和观看记录；删除档案会清除该档案的全部记录和遥控设备。首次使用需要创建或解锁档案，PIN 可选。
- **设备（Device）** 由客户端生成稳定 ID，类型为 `tv`、`iphone`、`mac` 或 `web`。Apple TV 每 4 秒发送一次心跳，15 秒内没有心跳显示为离线。服务端接受 `tv` 与 `mac` 作为遥控目标；当前 Apple TV 客户端轮询并执行指令，iPhone 遥控页只列出 `tv`。Mac 客户端目前只同步播放进度，不发送心跳、不消费遥控指令。
- **播放进度（Progress）** 按内容键保存，时间单位为秒。进度达到片的 3 秒后出现；完成（剩余不足 2% 或最后 3 秒）后自动移出“继续观看”。最近 200 条由客户端保留。
- **片单（List）** 有三种：`favorites`（收藏）、`later`（稍后观看）、`watched`（观看记录，包含已看完的影片）。进度达到 3 秒会写入观看记录，完成时自动移出稍后观看。
- **内容键（key）** 由客户端生成，是跨设备匹配同一文件的稳定标识。当前所有客户端使用**文件级路径键**：`path:<来源地址哈希前 16 位>:<相对路径哈希前 16 位>`。来源地址先规范化为小写协议/主机、去掉查询与片段并去掉路径末尾的斜杠；哈希均为 UTF-8 字节的 SHA-256 十六进制前 16 位。Apple TV 的 `TVMovie.syncKey` 与 Mac 的 `cinemaContentKey` 使用同一算法，因此即使 Apple TV 有 NFO/TMDB 资料、Mac 只有文件名，也能匹配进度。NAS 只把键当作不透明的 UTF-8 字符串保存。
- **多服务器片库** 在 Apple TV 本地合并：每个已连接片库分别扫描、缓存，再按“显示去重键”去重后统一展示。显示去重键优先使用 IMDb 编号，其次 TMDB 编号，再其次规范化片名/年份（剧集附加季集号），最后回退到文件级路径键；它只用于片库展示和合集。收藏、进度与观看记录使用上面的文件级路径键，所以同一部影片的不同服务器副本会各自保留记录；同一份文件在 Apple TV、iPhone 和 Mac 上始终共用记录。iPhone 等设备可以在遥控页看到同步后的“继续观看”，并让 Apple TV 从相同位置续播。

服务端数据保存在现有的 SQLite 数据库（默认 `FILE_ROOT/.api-ssh/playground.sqlite3`）。若通过 Docker 使用 `/data` 数据卷，则跟随数据卷持久化。首次启动会自动建表，无需手动迁移。

## 认证与隐私

1. `list_profiles` 返回档案的公开信息（名称、颜色、是否有 PIN），不返回记录。
2. `create_profile` 或 `unlock_profile` 成功后返回一次性创建的设备令牌（64 位十六进制）。客户端应保存到系统钥匙串，不能写入日志或分享给其他服务器。
3. 其余操作在请求中携带 `token`。服务端只保存令牌的 SHA-256 摘要；令牌有效期 180 天，删除档案或修改 PIN 会撤销旧令牌。PIN 用 Argon2 哈希保存，连续输错 5 次后锁定 60 秒。
4. 同一台星巡服务原本的连接密钥由所有受信任设备共享。观影 PIN 用于区分家庭成员的记录和防止误切换，不是对抗持有服务器连接密钥者的加密边界。需要强隔离时，请为不同人群分别部署服务实例。
5. 令牌、PIN 和遥控内容都位于现有加密请求内。服务端不会把影片路径、观看记录或遥控指令写入常规访问日志。

## 时间与增量同步

服务端返回毫秒时间戳。每个档案有单调递增的 `revision`，只有进度与片单的实际变更会增加它；设备心跳和遥控指令不会让其他设备的同步失效。

- `sync` 带 `since` 时只返回 `rev > since` 的行，删除用 `removed: true` 墓碑表示。
- 客户端首次同步（不带 `since`）或 `since` 大于服务端 `revision` 时，返回 `reset: true` 与当前有效数据，客户端应清空本地缓存再应用。
- `update_progress` 和 `set_list` 的响应直接返回本次修改的行，客户端可以立即合并而无需再次拉取。
- 没有变化时 `sync` 响应中的 `progress` 与 `lists` 为空，`revision` 保持不变。

## 操作

> 下列字段均为 snake_case。带 `?` 的字段可省略。错误响应保持现有形式：`{"error": "可读说明"}`。

### 档案

| action | 请求 | 响应 |
| --- | --- | --- |
| `list_profiles` | — | `{profiles: [Profile]}` |
| `create_profile` | `{name, pin?, color?}` | `{profile, token, revision}` |
| `unlock_profile` | `{id, pin?}` | `{profile, token, revision}` |
| `update_profile` | `{token, name?, pin?}`，`pin: ""` 表示清除 | `{profile}` |
| `delete_profile` | `{token}` | `{deleted: true}` |

`Profile`：`{id, name, color, has_pin, created_at, updated_at}`。`name` 为 1–24 个字符且不区分大小写唯一；`pin` 为 4–8 位数字；`color` 为 `#RRGGBB`，默认 `#F2B24C`。

### 同步

| action | 请求 | 响应 |
| --- | --- | --- |
| `sync` | `{token, device: {id, name, kind}, since?}` | `{profile, revision, reset, progress: [Progress], lists: [List]}` |
| `update_progress` | `{token, device_id, entries: [ProgressUpdate]}` | `{revision, progress: [Progress], lists: [List]}` |
| `set_list` | `{token, device_id, kind, key, value, item?}` | `{revision, list: List}` |

`ProgressUpdate`：`{key, time, duration, completed?, remove?, title?, server_id?, path?, year?, season?, episode?}`。

- `remove: true` 清除该内容键的继续观看进度。
- 非完成进度在 `time >= 3` 时保存；`time < 3` 不产生进度，并会清除同一内容键的旧进度。
- `completed: true`，或 `time` 达到完成阈值时，服务端移除继续观看进度、写入一条 `watched`，并移除同一内容键的 `later`。
- 渲染进度条需要的 `duration` 必须大于 0，`time` 会被限制在 `[0, duration]`。一次请求最多 50 条。
- `set_list.value` 为布尔值；`false` 会写入 `removed: true`。`kind` 为 `favorites`、`later` 或 `watched`。`item` 为 `{title?, year?, season?, episode?, server_id?, path?}`。

`Progress`：`{key, time, duration, completed, server_id, path, title, year?, season?, episode?, updated_at, removed}`。

`List`：`{key, kind, removed, updated_at, item: {title?, year?, season?, episode?, server_id?, path?}}`。

### 遥控

| action | 请求 | 响应 |
| --- | --- | --- |
| `heartbeat` | `{token, device: {id, name, kind}, state?}` | `{revision, commands: [Command], server_time}` |
| `devices` | `{token}` | `{devices: [Device], server_time}` |
| `command` | `{token, device_id, command, value?, key?, title?, server_id?, path?}` | `{command}` |
| `ack` | `{token, device_id, ids: [string]}` | `{acked}` |
| `remove_device` | `{token, device_id}` | `{removed: true}` |

`state` 是 Apple TV 当前播放快照，或者 `null`：`{key, title, server_id, path, time, duration, playing}`。心跳中省略 `state` 与传入 `null` 都表示“当前没有播放”，会清空快照；`sync` 不会改动它。心跳也兼作指令轮询：服务端返回该设备尚未确认且未过期的指令，按创建时间排序。

`Command`：`{id, action, value?, key?, title?, server_id?, path?, created_at, expires_at}`。注意发送指令的请求字段是 `command`（外层的 `action` 固定为 `command`），返回对象里执行的指令名仍叫 `action`。允许的 `action`：

- `play`、`pause`、`toggle`、`stop`；
- `seek`：`value` 为绝对秒数；
- `skip`：`value` 为相对秒数，可正可负；
- `open`：`key` 必填，`value` 为起始秒数（默认 0），`title`/`server_id`/`path` 可用于在 Apple TV 上定位影片。

目标设备必须在 15 秒内有心跳（在线），否则返回“设备当前离线”。指令 20 秒后过期；每台设备最多保留 24 条未确认指令。Apple TV 执行后必须用 `ack` 确认，避免重复执行；`open` 与播放控制是幂等的，重复执行只影响播放位置。

`Device`：`{id, name, kind, last_seen, online, state}`。

## 客户端接入要点

- **Apple TV**：连接后拉取档案列表；没有可用档案时展示“谁在观看”。前台每 4 秒心跳并轮询指令，每 20 秒拉取增量；播放时把快照放进心跳，停止播放时发送 `state: null`。连接多个片库时，**第一个连接的服务器**保存观影协同数据，各片库使用同一份档案状态；影片按显示去重键合并并优先保留第一台服务器的副本，进度和片单使用文件级路径键。收到 `open` 后在该片库中按内容键（并优先匹配 `server_id` 与 `path`）找到对应影片，以 `value` 为起点播放；`seek` 是绝对秒数，`skip` 基于当前位置。升级前保存在本机的收藏和进度会在首次选择档案时迁移到 NAS（每个服务实例只被一个档案认领一次）。
- **iPhone**：在现有星巡运维客户端里解锁同一档案后，通过 `devices` 列出在线的 Apple TV 并发送指令；通过 `sync` 展示“继续观看”，点击条目发送 `open`，Apple TV 即从同步进度继续播放。iPhone 自己的心跳类型为 `iphone`，不会出现在遥控目标列表中。
- **Mac**：在“系统设置 → 影院协同”选择同一档案后，播放片库文件时使用该档案令牌上报 `update_progress`，开始播放前读取同步进度并从该位置继续。Mac 设备类型为 `mac`，当前只同步进度，不轮询遥控指令。Mac 的 `server` 地址和相对文件路径生成的路径键与 Apple TV 完全一致；移动或重命名文件后，会按新文件的键重新开始记录。

## 兼容旧服务端

旧版服务不识别 `cinema` 操作，会返回“请求格式无效”。客户端应把这种情况视为“未启用协同”：继续使用本机记录与单服务器播放，不阻塞连接和播放；升级服务端后重新进入设置即可启用。

## 验证

服务端测试位于 `src/cinema.rs` 的单元测试，HTTP 集成测试见 `tests/cinema.mjs`：

```sh
cargo test --locked cinema
cargo build --locked
node tests/cinema.mjs
```

Apple TV 测试：

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project XingxunTV.xcodeproj -scheme XingxunTV \
  -destination 'platform=tvOS Simulator,name=Apple TV 4K (3rd generation) (at 1080p)' test
```
