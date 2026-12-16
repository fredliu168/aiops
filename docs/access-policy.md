# 管理入口访问策略

公网 HTTPS 反向代理只转发 `LISTEN` 指定的客户端 API 入口；该入口不注册网页、静态资源、账号登录或用户管理页面。

| 入口 | 默认值 | 用途 |
| --- | --- | --- |
| `LISTEN` | `127.0.0.1:8010` | 客户端加密 API、文件传输、Terminal、Playground、浏览器 TCP 代理、MCP |

同一个 `LISTEN` 端口上的 MCP 入口 `/mcp`（以及 `/mcp/<key>`）只接受桌面客户端生成的访问密钥：

- 默认使用 `Authorization: Bearer <key>`，也兼容 `X-MCP-Key`、`X-Api-Key` 和路径密钥；
- 密钥由桌面客户端「系统设置 → AI 访问密钥（MCP）」生成，可设置有效期，可重置或删除；
- 服务端只保存 SHA-256 摘要，完整密钥只在生成时显示一次；过期、重置或删除后立即返回 401。

MCP 与加密客户端 API 共用同一入口和 TLS 终止，不引入新的端口或网页界面。密钥等同于服务器管理权限，反向代理和日志系统不应记录完整密钥；使用路径方式时尤其要注意访问日志中的 URL。详见 [MCP 文档](mcp.md)。
当前服务只打开 `LISTEN` 指定的客户端 API 入口，不包含网页、静态资源或账号管理路由。反向代理应继续指向 API 端口；默认仅监听回环地址。

HTTP 明文仅用于回环或受限的反向代理内部链路；公网应只发布 HTTPS 443，不应发布后端 8010。

`/health` 返回基本存活状态；`/v1/challenge` 提供一次性挑战。其余操作继续要求现有加密认证或短期传输/会话票据。
“仅客户端访问”指公网不提供网页操作界面；持有管理密钥的其他程序仍可调用协议，不能通过 User-Agent 判断可信客户端。

服务端镜像不包含 Web 管理界面静态资源或 file-viewer 前端组件。客户端本地网页渲染与 `/v1/browser-proxy` 出口代理保留。

验证：

```sh
cargo build --locked
node tests/smoke.mjs
node tests/playground.mjs
node tests/mcp.mjs
```
