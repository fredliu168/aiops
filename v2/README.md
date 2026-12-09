# 星巡 v2：插件化客户端与管理协议

状态：**架构设计稿 / 协议草案**，2026-12-10。此目录尚不是已实现的 v2 客户端。

目标是让编辑器、资源管理器、文件管理器、Terminal、容器管理和 AI 助手分别开发、分别发布、动态加载，并在业务插件更新时保持客户端、连接和长任务运行。

已确认的框架方向（2026-12-10）：**Tauri 2 + Rust 核心 + TypeScript 插件 SDK**；官方 UI 插件使用 React / Vite。具体实现仍须通过 M0 的双平台验证，依据见 [框架决策](docs/adr/001-client-framework.md)。

## 设计索引

| 内容 | 入口 |
| --- | --- |
| 范围、用户场景、优先级与验收 | [需求](docs/requirements.md) |
| 客户端 / 服务端分层、目录与信任边界 | [架构](docs/architecture.md) |
| 插件独立开发、权限、生命周期与热更新 | [插件系统](docs/plugin-system.md) |
| 客户端与服务端的认证、RPC、事件、数据流 | [协议](docs/protocol.md) |
| 开发阶段、完成条件与 v1 迁移 | [开发路线](docs/roadmap.md) |
| Tauri / Flutter / Electron 的选择依据 | [ADR-001](docs/adr/001-client-framework.md) |
| 机器可读约束 | [JSON Schemas](protocol/) |
| TypeScript 类型契约 | [contracts](packages/contracts/src/index.ts) |
| 三类 UI 插件与资源 Provider 清单 | [examples/plugins](examples/plugins/) |

## 三项关键约定

1. **业务全部插件化**。核心仅保留运行时、权限执行、设备身份、连接、任务与更新信任链。插件通过 SDK 获取受限句柄，不直接持有服务器密钥。
2. **开发热重载与发布热更新分别定义**。开发期支持局部 HMR；发布期支持已签名插件包的校验、切换和回滚。两者都不等同于任意加载本机动态库。
3. **界面生命周期与业务任务分离**。重载编辑器不丢未保存文本，重载文件管理器不终止上传，重载 Terminal 界面不销毁 PTY。

## 运行契约检查

```sh
cd v2
npm ci
npm run check
```

检查 JSON Schema、协议与插件示例，以及 TypeScript 类型一致性。这里的检查不代表热重载、沙箱或 v2 服务端已经实现。

v1 的 Flutter 客户端和 Rust 服务保留在原目录；M0/M1 完成前继续承担现有生产功能。v2 架构改造不自动更新生产服务器，也不自动迁移现有密钥或服务器数据。
