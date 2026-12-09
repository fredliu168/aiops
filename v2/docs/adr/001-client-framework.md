# ADR-001：客户端框架

状态：**用户已确认采用 Tauri + TypeScript（2026-12-10），实施细节通过 M0 验证**。当前尚未替换 Flutter 客户端。

## 决策问题

v2 要求发布后动态增加与更新 UI 插件，编辑器、资源树和文件管理器可独立开发。开发时热重载、业务包运行时加载、原生二进制升级是三个不同生命周期。

## 对比

| 方案 | 动态 UI 插件 | 原生 / 浏览器一致性 | 成本与风险 |
| --- | --- | --- | --- |
| Tauri 2 + Rust + TypeScript | 自建签名包与 JS 插件运行时 | 系统 WebView；需分别验证 WKWebView / WebView2 | 核心与现有 Rust 经验衔接；沙箱、代理与停靠容器需要实测 |
| Electron + TypeScript + Rust sidecar | 同样可自建 JS 插件宿主 | 内置 Chromium，渲染版本较一致 | 交付体积、内存与 Chromium 更新负担较大；仍需设计权限与热更新 |
| Flutter + 插件 WebView | Web 插件可更新，Flutter 组件仍随宿主发布 | Flutter 外壳 + 两种 UI 栈 | 可复用现有窗口，但 Web 与 Flutter 的焦点、输入、拖放和布局适配更复杂 |
| 纯 Flutter / 原生动态库 | 不能把 Flutter 开发热重载当作已完成的跨平台发布机制 | 原生体验可保留 | 需要另建代码更新体系，且有 ABI、签名和可靠卸载等约束 |

Flutter 官方 Deferred Components 文档描述的是 Android / Web 机制；不能据此假定现有 Flutter Desktop Release 已支持任意下载并加载新 Dart 业务模块。[官方说明](https://docs.flutter.dev/perf/deferred-components)、[API 范围](https://api.flutter.dev/flutter/services/DeferredComponent-class.html)。

## 已选方向

- 宿主：Tauri 2 + Rust。Rust 核心负责设备身份、权限、连接、任务、文档和插件包管理。
- 业务插件：TypeScript ES Modules；官方 UI 插件 React + Vite，第三方可用其他框架，只通过 SDK / JSON 交换数据。
- 服务端：Rust Gateway + Broker；业务服务逐步拆成可独立部署的服务插件。WASM Component / 受控 sidecar 为后续候选。
- 编辑器：Monaco 作为首个候选；终端：xterm.js。选型需验证中文输入、剪贴板、可访问性与大文件行为。
- 不把 Tauri 官方 Rust 插件当作动态业务插件。官方插件主要是原生集成的一部分，内核依赖仍随应用构建；动态加载由星巡自己的插件运行时负责。[Tauri 插件开发](https://v2.tauri.app/develop/plugins/)。

## 隔离原则

Tauri 权限可作用于窗口 / WebView，多个 capability 的权限会合并，部分平台不能区分 iframe 与父窗口的 IPC。因此首版用独立 WebView 容器绑定插件身份，不以同一主页面中的普通 iframe 作为唯一权限边界。[Capabilities](https://v2.tauri.app/security/capabilities/)、[安全模型](https://v2.tauri.app/security/)。

独立 WebView 不等于保证独立 OS 进程。工作线程、扩展宿主进程与核心看门狗分别承担计算隔离和故障恢复。

## M0 的四个否决条件

1. macOS 与 Windows 的 Release 均能动态装入、刷新并回滚独立插件包。
2. 插件无权调用任意 Tauri 文件 / Shell 命令，不能冒充另一插件或工作台。
3. 本地浏览器在两平台都能强制使用服务器出口；页面无核心 IPC 权限。
4. Monaco、终端、中文输入、快捷键与多窗口行为达到可用标准。

任一条件无法达成：先记录失败证据与备选方案，再决定原生适配器投入；如需更换框架，另立 ADR 并与用户确认。不能仅因为开发 Demo 可运行就冻结框架。原生停靠式多 WebView 若依赖 unstable API，必须单独验证和固定版本；首版可使用独立插件窗口。
