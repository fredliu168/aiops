# 契约文件的范围

- `plugin-manifest.schema.json`：包清单的结构、入口路径、runtime / kind 配对和权限声明格式。
- `rpc.schema.json`：JSON-RPC envelope 的四类形态；星巡请求必须带 `meta.apiVersion`。完整 profile 另检查方法、notification 与幂等规则。
- `method-catalog.json`：首批 20 个方法的目标、能力名、变更 / 幂等语义及参数 schema。它是初始切片，尚未覆盖协议文档列出的全部业务；返回结果、认证 DTO、完整事件、安装包和二进制帧 schema 在 M0/M1 补齐并冻结。
- `../packages/contracts/src/index.ts`：SDK 消费方的手写类型草案，尚未由 schema 自动生成。M1 应建立共享生成源及 Rust / TS 双向互操作测试，避免类型漂移。

`npm run check` 校验示例清单、RPC、方法参数、错误输入和 TypeScript 使用示例。结构校验通过不表示包可信、资源已授权或 IPC 已隔离；签名、规范路径解析、版本范围解析、调用链、大小预算和跨平台隔离均须由运行时实施。

清单中的 `dev.xingxun.*` 仅为开发示例，没有负载文件或签名，不能当作发行插件安装。`engines` 使用 npm semver range 语义；当前 schema 仅约束非空，安装器须使用成熟 semver 库实际比较。

事件服务端通知 `events.deliver` 属于服务端专用消息，不能由插件作为请求伪造。完整事件 schema 会独立登记方向与载荷，当前请求目录没有开放该入口。
