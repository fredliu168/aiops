# 管理入口访问策略

公网 HTTPS 反向代理只转发 `LISTEN` 指定的客户端 API 入口；该入口不注册网页、静态资源、账号登录或用户管理页面。

| 入口 | 默认值 | 用途 |
| --- | --- | --- |
| `LISTEN` | `127.0.0.1:8010` | 客户端加密 API、文件传输、Terminal、Playground、浏览器 TCP 代理 |
| `WEB_LISTEN` | `127.0.0.1:8011` | 仅服务器本机访问的完整管理网页 |

`WEB_LISTEN` 只能是 `127.0.0.0/8` 或 `::1` 的回环地址，配置公网或内网地址会拒绝启动。
设置为空字符串可关闭 Web 页面。公网入口始终没有页面路由，即使反向代理传入伪造的 Host、Origin、X-Real-IP、X-Forwarded-For 也不会放行页面。

已有 HTTPS 反向代理继续指向原来的 API 端口，**不要把 8011 转发到公网**。
主机网络 Docker 部署可在服务器上访问 `http://127.0.0.1:8011`；其他网络模式下回环地址位于容器内部，默认不发布到宿主机。
HTTP 明文仅用于回环或受限的反向代理内部链路；公网应只发布 HTTPS 443，不应发布后端 8010。

`/health` 返回基本存活状态；`/v1/challenge` 提供一次性挑战。其余操作继续要求现有加密认证或短期传输/会话票据。
“仅客户端访问”指公网不提供网页操作界面；持有管理密钥的其他程序仍可调用协议，不能通过 User-Agent 判断可信客户端。

服务端镜像不再提供 Chromium、noVNC 或远程桌面浏览器。客户端的本地网页渲染与 `/v1/browser-proxy` 出口代理保留。

验证：

```sh
cargo build --locked
node tests/web-access.mjs
node tests/smoke.mjs
node tests/playground.mjs
```
