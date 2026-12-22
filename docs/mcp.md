# MCP（AI 访问服务器）

## 桌面客户端的本地 SSH 接入

在「系统配置 → MCP 接入」选择「本地 SSH」。此模式通过桌面客户端使用已有 SSH 连接，远端需要 Python 3，无需安装星巡服务端或开放新端口。

1. 在「我的服务器」保存 SSH 记录，手动登录一次并核对主机指纹。
2. 点「生成访问密钥」。本机安全存储保存独立密钥和授权选择。所有主机初始均未授权，逐台勾选后默认为只读，可单独改成读写。
3. 启用本地服务，点「复制 MCP 配置」。将 JSON 中的 `mcpServers.xingxun-ssh` 加入可信客户端。配置包含本地 Bearer 密钥，不包含 SSH 密码。不要将它提交到仓库。
4. 保持星巡运行。MCP 客户端先调用 `list_servers`，从返回值中选择 `id` 作为后续调用的 `server_id`。权限变化后可重新获取工具列表。

服务只在本机 `http://127.0.0.1:18765/mcp` 接收 [Streamable HTTP](https://modelcontextprotocol.io/specification/2025-06-18/basic/transports#streamable-http) 请求。当前登录的 SSH 连接会直接复用。其他主机需已保存密码且指纹匹配，单次调用结束即断开临时 SSH 连接。即使在星巡里断开 SSH，已保存密码且仍有授权的主机也可以按需重连。要撤销访问，请取消勾选该主机或关闭本地服务。

| 权限 | 工具 | 确认规则 |
| --- | --- | --- |
| 只读及读写 | `list_servers`、`server_status`、`list_directory`、`nginx_info`、`docker_containers`、`docker_images` | 仅返回授权范围内的清单和状态 |
| 只读及读写 | `read_file` | 逐次确认发送文件内容，支持最大 1 MiB 的 UTF-8 文本 |
| 读写 | `write_file`、`delete_file`、`execute_command`、`nginx_reload`、`docker_container` | 每次显示目标和参数，点「仅允许本次」才执行 |

文件路径从远端根目录开始。新建文件不会覆盖同名文件，覆盖时需传入 `read_file` 返回的原文件 `sha256`。容器操作支持启动、停止和重启。命令使用 SSH 账号权限，确认前请核对完整命令。拒绝、关闭确认框或 60 秒未确认都会取消该请求。撤销授权无法回滚已经在远端执行的操作。

重新生成密钥会立即废止旧密钥，请重新复制配置。删除密钥会关闭服务。关闭设置窗口不会中断服务，退出桌面客户端后停止，下次启动需手动启用。

## 星巡服务端接入

以下说明适用于「星巡服务端」标签。服务端在现有 `LISTEN` 端口上提供 MCP 入口 `/mcp`，不额外开放端口。AI 客户端使用桌面客户端里设置的访问密钥，通过 MCP Streamable HTTP（JSON-RPC 2.0）上传下载文件、执行命令和控制容器。密钥的创建、有效期、重置和删除都在桌面客户端「Dock → 系统配置 → MCP 接入」或「系统设置 → AI 访问密钥（MCP）」中完成。

## 密钥

- 每台服务器同时只有一个 MCP 访问密钥；生成新密钥即替换旧密钥，旧密钥立即失效。
- 生成时可以选择 `1 小时`、`24 小时`、`7 天`、`30 天`、`90 天` 或永不过期；也可以随时「应用有效期」修改。
- 服务端只保存密钥的 SHA-256 摘要和首尾片段，完整密钥只在生成或重置时返回一次。状态查询只显示 `mcp_abcd...wxyz` 形式的预览。
- 支持自定义密钥：至少 32 个、最多 128 个可打印 ASCII 字符，不能包含空格，也不能与服务器管理密钥相同。
- 密钥过期、删除或重置后，后续 MCP 请求立即返回 401。

### 管理密钥的操作

这些操作走原有的加密客户端 API（`POST /v1/challenge` + `POST /v1/call`），需要服务器管理密钥：

| 操作 | 说明 |
| --- | --- |
| `mcpkeystatus` | 查询是否已配置、预览、创建时间、有效期、最近使用时间 |
| `mcpkeyset` | 设置密钥：`{key?, expires_in?}` 或 `{key?, expires_at?}`；不传 `key` 时随机生成 |
| `mcpkeyexpiry` | 只修改有效期：`{expires_in?}` / `{expires_at?}`，不改变密钥本身 |
| `mcpkeyreset` | 生成新密钥并替换旧密钥：`{expires_in?}` / `{expires_at?}` |
| `mcpkeydelete` | 删除密钥 |

`expires_at` 是 Unix 秒。`expires_in` 是相对当前时间的秒数，`0` 或省略表示永不过期。`mcpkeyset` / `mcpkeyreset` 的响应包含 `key`（完整明文，仅此一次）和 `status`。

## 连接与认证

在 Dock 点击齿轮进入「MCP 接入」。未连接时可选择已保存的服务器，连接后显示当前服务器。点击「复制地址」可获取完整的 `<服务器地址>/mcp`，包括服务器 URL 中的端口和路径前缀。「复制用法」会复制地址、传输方式和认证头格式。

选择「JSON」或「Claude Code」即可预览并复制客户端配置或终端命令。Windows 版生成的命令适用于 PowerShell。刚生成或重置密钥时，配置和命令会包含本次返回的完整密钥。重新打开后只能复制模板，请把 `<MCP_KEY>` 替换为此前保存的 MCP 密钥。

认证方式（任选一种）：

```http
Authorization: Bearer mcp_0123456789abcdef...
```

也接受 `X-MCP-Key: <key>`、`X-Api-Key: <key>`，或把密钥放在路径中：`POST /mcp/<key>`。路径方式方便不支持自定义请求头的客户端，但反向代理访问日志可能记录 URL，生产环境优先使用请求头。

请求必须带 `Content-Type: application/json`。协议版本取客户端 `initialize` 中的 `protocolVersion`，服务端支持 `2025-06-18`、`2025-03-26`、`2024-11-05`，否则回落到最新版。

### 示例

初始化：

```sh
curl -sS https://example.com/mcp \
  -H 'Authorization: Bearer mcp_...' \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"curl","version":"1"}}}'
```

列出工具：

```sh
curl -sS https://example.com/mcp \
  -H 'Authorization: Bearer mcp_...' \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
```

执行命令：

```sh
curl -sS https://example.com/mcp \
  -H 'Authorization: Bearer mcp_...' \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"execute_command","arguments":{"command":"uptime"}}}'
```

### AI 客户端配置

Claude Code：

```sh
claude mcp add --transport http xingxun https://example.com/mcp \
  --header "Authorization: Bearer mcp_..."
```

Cursor / Claude Desktop 等使用 JSON 配置的客户端：

```json
{
  "mcpServers": {
    "xingxun": {
      "type": "http",
      "url": "https://example.com/mcp",
      "headers": {"Authorization": "Bearer mcp_..."}
    }
  }
}
```

部分客户端把这种传输叫 `streamable-http`，把 `type` 改成对应名称即可；URL 和请求头不变。

## 工具

文件路径都是相对 `FILE_ROOT` 的路径；`..`、绝对路径、`.api-part-*` 等越界路径会被拒绝。文件写入/读取上限 4 MiB，单次下载最多 4 MiB，命令输出每路最多 1 MiB。

| 工具 | 说明 |
| --- | --- |
| `server_status` | 主机名、内核、运行时间、负载、内存、磁盘、服务端版本 |
| `list_directory` | 列出目录直接子项，每次最多 100 项，用返回的 `next` 作为 `after` 翻页 |
| `read_file` | 读取文件；UTF-8 文本按 `utf8` 返回，否则按 `base64` 返回，默认最多 1 MiB |
| `download_file` | 按 `offset` / `length` 分块下载文件，`data` 为 base64，返回 `next` 和 `eof` |
| `write_file` | 创建或覆盖文件；`encoding` 为 `utf8`（默认）或 `base64`；覆盖需 `overwrite: true`；缺父目录需 `create_parents: true` |
| `delete_path` | 删除文件或目录；删除非空目录需 `recursive: true` |
| `move_path` | 把文件/目录移动到同一根目录下的目标目录 |
| `execute_command` | 以服务账号执行非交互命令，返回 stdout、stderr、退出码、最终目录；超时 1–120 秒，默认 30 秒 |
| `docker_containers` | 列出全部容器（含已停止） |
| `docker_images` | 列出镜像 |
| `docker_start` / `docker_stop` / `docker_restart` | 按容器 ID 或名称启停、重启 |
| `docker_remove` | 删除容器；运行中的容器需 `force: true` |
| `docker_remove_image` | 按镜像 ID 或 `repo:tag` 删除镜像 |
| `container_logs` | 读取容器最近 `tail` 行日志（默认 200，最多 2000） |

工具执行失败时返回 `isError: true` 和错误文本，不会中断 MCP 会话；未知工具或参数错误返回 JSON-RPC `-32602`。

## 限制与安全

- 密钥等同于服务器管理权限：可以执行任意非交互命令、读写 `FILE_ROOT`、控制 Docker。只交给可信的 AI 客户端，并设置合理有效期。
- 服务端只保存密钥摘要；管理密钥和 MCP 密钥都不写入日志。使用路径方式认证时，请注意反向代理日志会记录 URL。
- 认证失败按全局窗口限流：60 秒内失败 50 次后返回 `429`，并带 `Retry-After: 60`。
- 请求体上限沿用全局 8 MiB，因此单次 base64 写入实际上限约 4 MiB 原始数据。
- MCP 请求与普通 API 共享同一端口和 TLS 终止；公网部署仍应只发布 HTTPS 443，后端 `LISTEN` 保持回环或受限内网。
- 文件工具受 `FILE_ROOT` 约束；`execute_command` 与 Docker 工具沿用客户端原有能力边界（服务账号与 Docker socket 权限）。
