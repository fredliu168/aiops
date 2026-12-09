# 星巡 v2 协议草案

状态：`2.0-draft.1`。以下为拟定协议，不代表服务端已注册这些入口。v1 `/v1/*` 格式保持独立，不复用版本号或悄悄改变加密含义。

## 1. 通信面

| 通信面 | 入口 / 载体 | 用途 |
| --- | --- | --- |
| 本机插件 IPC | 受限 Broker，JSON-RPC 2.0 消息 | 插件调用本机文档、视图、任务和远端服务 |
| 服务能力发现 | `GET /v2/meta`，HTTPS | 最小版本、serverId、协议范围、认证方式；无命令或路径数据 |
| 设备认证 | `/v2/auth/*`，HTTPS | 注册、挑战、会话与撤销 |
| 控制面 | `WSS /v2/connect`，子协议 `xingxun.rpc.v2` | 短 RPC、任务与事件，不传大文件块 |
| 短请求回退 | `POST /v2/rpc`，HTTPS | 与控制面相同 DTO 与认证；不提供未认证降级 |
| 流数据 | `WSS /v2/streams`，子协议 `xingxun.streams.v2` | PTY、Agent 输出、浏览器 TCP 逻辑通道 |
| 大文件 | `/v2/transfers/{transferId}`，HTTPS | 分块上传、Range 下载与续传 |

核心使用独立的控制与数据连接预算。批量文件传输不占用控制 WebSocket；浏览器和终端也不无限共用单个 TCP 连接，避免某个慢流阻塞所有交互。初始数据池上限为每服务器 4 条 WSS，具体调度在 M0 测量。

P0 使用 TLS 1.3 优先、TLS 1.2 兼容；认证与授权独立执行。TLS 内不默认重复套一层自制 AES 帧。若部署明确要求 TLS 终止代理不可读取业务内容，另定义使用成熟端到端协议库的可选 profile，需单独审查、协商和测试。

## 2. 设备注册与会话

### 注册

1. 管理员通过本机管理入口生成一次性、限时、限权限的 enrollment token。
2. 客户端原生核心生成 Ed25519 设备密钥，私钥存系统凭证库，不交给插件。硬件密钥不是 P0 的前提。
3. `POST /v2/auth/enroll` 提交 token、公钥、设备显示名。验证成功后消费 token，返回 deviceId、serverId 与权限摘要。
4. 注册 token 默认有效 5 分钟；已使用、过期或权限不足时拒绝。旧 64 位管理密钥只用于明确允许的 v1 迁移适配，不作为所有设备共享的 v2 长期身份。

### 会话

- `POST /v2/auth/challenge`：提交 deviceId、clientNonce；返回 challengeId、serverNonce、serverId、audience、issuedAt、expiresAt。
- `POST /v2/auth/session`：提交 challengeId 和设备对挑战 transcript 的签名。
- transcript 使用 RFC 8785 JCS，字段为 `context="xingxun.session.v2"`、deviceId、challengeId、clientNonce、serverNonce、serverId、audience、expiresAt。
- audience 是服务端配置的公开 HTTPS origin，客户端与实际选择的 origin 核对；不信任任意传入的 Host / X-Forwarded-For。
- 签名验证、挑战过期和单次消费必须具备原子语义；按来源、设备和全局设置限流。
- 返回短期 opaque access token（默认 10 分钟）与可轮换 refresh token（默认 7 天）；刷新令牌重用触发会话撤销。
- 核心通过 Authorization header 建立 HTTPS / WSS；令牌不得写入 URL、日志、插件状态或浏览器页面。
- 撤销设备关闭会话并更新活动通道授权。每次变更操作仍检查服务端 grant，不能只在连接建立时检查一次。

凭证库、JCS、Ed25519 均使用成熟实现；设计文档不是密码算法实现说明。服务器证书校验默认开启，企业 CA / pin 更新有独立信任流程。仅开发模式可提供显式、限连接的测试例外，发行环境不能静默关闭校验。

## 3. JSON-RPC 消息

采用 [JSON-RPC 2.0](https://www.jsonrpc.org/specification)，星巡 profile 要求请求参数为对象，ID 为字符串。`meta` 是协议扩展，包含版本、deadline、traceId 和幂等键。

```json
{
  "jsonrpc": "2.0",
  "id": "req-0001",
  "method": "fs.list",
  "params": {"resourceId": "res-root", "limit": 100},
  "meta": {"apiVersion": "2.0", "traceId": "trace-0001", "timeoutMs": 10000}
}
```

```json
{
  "jsonrpc": "2.0",
  "id": "req-0001",
  "result": {"entries": [], "nextCursor": null, "revision": "r7"},
  "meta": {"traceId": "trace-0001"}
}
```

```json
{
  "jsonrpc": "2.0",
  "id": "req-0001",
  "error": {
    "code": -32002,
    "message": "Permission denied",
    "data": {"kind": "PERMISSION_DENIED", "retryable": false, "traceId": "trace-0001"}
  }
}
```

- `id` 只关联一次请求，不是幂等键；同一连接不得重用尚未完成的 ID。
- `timeoutMs` 是调用预算；核心扣除本机排队耗时再转发，服务端应用自身上限。长任务先返回 TaskHandle。
- 插件传入的 pluginId、generation、设备身份与权限不作为可信来源。核心依据受验证的 WebView / 实例和调用链注入；服务端依据认证设备和 grant 执行。
- P0 不支持 JSON-RPC batch 数组。集合操作使用明确的业务方法与任务语义。
- 变更操作必须有请求 ID；仅 `events.ack` 等明确登记的方法允许 notification。无 ID 的变更通知不执行，并记录协议违规。
- 控制消息最大 256 KiB，默认单连接在途请求上限 64；超限返回资源限制错误，不能无限排队。
- 方法未注册或版本不兼容要返回明确错误，不能 fallback 到 Shell 或对 `params` 求值。

## 4. 错误目录

保留 JSON-RPC 标准错误 `-32700`、`-32600` 至 `-32603`。业务错误：

| code | kind | 客户端处理 |
| --- | --- | --- |
| -32001 | AUTH_REQUIRED | 请求核心重新认证 |
| -32002 | PERMISSION_DENIED | 展示缺失能力与范围，不自动提升权限 |
| -32003 | SESSION_EXPIRED | 核心按刷新策略处理 |
| -32004 | VERSION_UNSUPPORTED | 显示所需 API / 插件版本 |
| -32005 | RESOURCE_CHANGED | 保留本地内容，要求冲突处理 |
| -32006 | CONFLICT | 展示幂等键、目标或任务冲突 |
| -32007 | DEADLINE_EXCEEDED | 查询原任务结果，不能自动重跑写操作 |
| -32008 | CANCELLED | 显示已确认的取消状态 |
| -32009 | RATE_LIMITED | 按有上限的 retryAfterMs 退避 |
| -32010 | RESOURCE_LIMIT | 说明队列、内存、磁盘或并发限制 |
| -32011 | PROVIDER_UNAVAILABLE | 保留资源视图，显示提供者不可用 |
| -32012 | EVENT_GAP | 清理该订阅的增量假设并重新取快照 |

错误可携带 requestId / traceId、阶段、目标与可重试提示；日志不包含 token、私钥、模型 key 或完整敏感文件内容。

## 5. 幂等、取消与不确定结果

- 读取方法可以按预算重试。删除、保存、Shell、镜像导入等变更必须显式设置 idempotencyKey。
- 服务端持久保存 `(deviceId, method, idempotencyKey, normalizedParamsHash, status, resultRef)`；相同键不同参数返回 CONFLICT。
- 验证权限后，先持久登记任务，再启动外部副作用；重复请求返回已有 TaskHandle。记录窗口默认 24 小时，仍在运行的记录不提前删除。
- 不宣称可实现任意 Shell 的 exactly-once。若服务在进程启动与记录更新之间崩溃，结果可能不确定，必须显示并提供核对，不得自动重执行。
- `requests.cancel` 取消未转成长任务的请求；`tasks.cancel` 对长任务发出取消请求。取消是请求，不保证底层外部操作可以撤销。
- 已提交的文件替换或已完成的任务返回真实结果，不因客户端较晚点击取消而伪装为 cancelled。

## 6. 事件与恢复

`events.subscribe` 指定 topic 与资源范围，返回 subscriptionId 和当前 cursor。事件通知如下：

```json
{
  "jsonrpc": "2.0",
  "method": "events.deliver",
  "params": {
    "subscriptionId": "sub-1",
    "seq": "42",
    "topic": "task.progress",
    "timestamp": "2026-12-10T00:00:00Z",
    "data": {"taskId": "task-1", "bytesDone": "4194304", "bytesTotal": "8388608"}
  }
}
```

- seq 是订阅内单调递增的 unsigned 64-bit 十进制字符串，避免 JavaScript 整数精度问题。
- 客户端在处理后发送 `events.ack`；恢复时携带最后确认 cursor。允许重复投递，消费者按订阅与序号去重。
- 无确认事件预算默认 1 MiB / 256 条；进度事件可合并，任务完成、审计等可靠事件必须保留或显式报 gap。
- 保留窗口过期或服务器重启无法重放时返回 EVENT_GAP，客户端重新读取快照。不得安静地丢弃后继续增量显示。
- 订阅有设备与资源权限；重连时重新授权。插件 generation 改变由本机 Broker 重新关联，旧实例拿不到新事件。

## 7. 二进制流帧

每个 WebSocket binary message 恰好一帧，头部 **24 字节**，多字节整数均为 big-endian：

| offset | 长度 | 字段 |
| --- | --- | --- |
| 0 | 4 | ASCII `AIO2` |
| 4 | 1 | frameVersion，初版 1 |
| 5 | 1 | type：DATA=1、WINDOW_UPDATE=2、FIN=3、RESET=4 |
| 6 | 2 | flags，初版必须为 0 |
| 8 | 4 | channelId，非 0；当前连接内不复用 |
| 12 | 8 | sequence，各方向、各 channel 从 0 递增 |
| 20 | 4 | payloadLength，须等于消息实际负载长度 |

- 通道由控制 RPC 创建并登记拥有者。数据 WSS 通过认证 header 和非凭证性的 transportId 与控制会话关联。
- P0 payload 上限 64 KiB，初始窗口 512 KiB，最大未消费 credit 16 MiB。
- DATA 按 payload 字节消耗对端 credit；WINDOW_UPDATE 的 payload 是 8 字节 unsigned credit，必须检查溢出与上限。
- FIN / RESET 不消耗数据窗口，但有独立的控制帧限流；所有帧都参与 sequence 检查。
- FIN 的 JSON payload 可包含最终字节数和 SHA-256；文件类流必须验证完整结束，不能把 socket EOF 当作成功。
- RESET 的 JSON payload 包含稳定错误码和能否重新关联任务；非法头、长度、flags 或序号触发通道 reset / 连接关闭。
- 不使用 WebSocket 压缩传输文件或已加密 / 已压缩流。TLS 提供传输机密性；上述 sequence 用于协议一致性，不充当自制密码 nonce。

PTY 可按保留的输出偏移重新关联；浏览器 TCP 连接断开后建立新连接。不能在新的 TCP 连接中重放未知位置的 TLS 字节。

## 8. 文件传输

### 上传

1. RPC `transfers.createUpload`：父目录 ResourceRef、文件名、总字节数、覆盖策略和期望 revision。
2. 返回 transferId、TaskHandle、chunkBytes（默认 4 MiB）与 nextOffset。
3. `PUT /v2/transfers/{id}/chunks`，Authorization header；`X-Xingxun-Offset` 为十进制字节偏移，`X-Xingxun-Chunk-SHA256` 为负载摘要。
4. 重复提交同一偏移、相同内容返回相同 nextOffset；内容不同或偏移不匹配返回 CONFLICT。
5. `transfers.commit` 携带总字节数和最终 SHA-256；验证完整性后原子发布。发布前不能替换原文件。

P0 每文件顺序块，多文件有限并发。取消 / 过期回收临时数据有明确策略。重启后使用设备身份与 transferId 查询已确认偏移，不重新依赖插件内存中的计数。

### 下载

RPC 创建下载任务，返回 revision、大小与读取一致性方式。HTTPS GET 使用 Range 与 If-Match；已观察到源文件变化时停止并返回 RESOURCE_CHANGED。

需要强一致快照时，服务端必须提供不可变快照或等价机制；没有实现时明确报告不支持，不以 inode + mtime 冒充密码学上的强一致。完成后校验总量和摘要，再将本地临时文件原子移动到用户选定目录。

### 展示

Task 事件携带 bytesDone、bytesTotal、rateBytesPerSecond、elapsedMs 和状态。字节数使用十进制字符串，速率数值有上限。客户端不把未知总量显示成 0% 已卡死。

## 9. 初始方法目录

完整、机器可读的起点见 [method-catalog.json](../protocol/method-catalog.json)。

| 域 | 方法示例 | 授权 / 行为 |
| --- | --- | --- |
| resources | list、resolve | 提供者与资源范围 |
| fs | list、stat、read、write、move、delete | 单独读写删除能力，revision 与幂等键 |
| transfers | createUpload、createDownload、status、commit、cancel | 任务所有者、文件范围与续传 |
| terminal | open、resize、attach、close | 明确执行账号、cwd 与会话所有者 |
| tasks | get、list、cancel | 只查看被授权任务 |
| containers / nginx / system | 读取与变更分开的方法 | 服务端限制，不借用通用任意命令入口绕过 |
| plugins | list、install、activate、reload、remove | 本机插件管理与权限确认 |
| documents | open、applyEdits、save、recover | 本机核心文档句柄，内部调用已授权的资源提供者 |

服务端业务插件必须注册方法 schema、授权器、预算、审计类别和任务语义；不能仅注册一个任意字符串方法处理器。

## 10. 版本与兼容

- 协议 major、Plugin API major、插件包版本、文档状态版本和二进制 frameVersion 分别管理。
- `/v2/meta` 返回可支持 API 版本与服务能力；本机核心还验证插件 manifest 的 engine 范围。
- 同 major 的新增可选字段通过协商启用；未知方法返回 VERSION_UNSUPPORTED / Method not found，不进入旧版 Shell fallback。
- 保持草案 schema / 类型 / 示例同步，冻结前完成 Rust、TypeScript 与两平台传输的互操作测试。
- 不支持的 v1 功能由兼容适配器明确标记；不把旧共享密钥解释为已具备设备权限隔离。
