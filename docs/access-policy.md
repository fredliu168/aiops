# 管理入口访问策略

公网 HTTPS 反向代理只转发 `LISTEN` 指定的客户端 API 入口；该入口不注册网页、静态资源、账号登录或用户管理页面。

| 入口 | 默认值 | 用途 |
| --- | --- | --- |
| `LISTEN` | `127.0.0.1:8010` | 客户端加密 API、文件传输、Terminal、Playground、浏览器 TCP 代理 |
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
```
