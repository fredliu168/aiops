# 总体架构

## 1. 核心与业务边界

“一切业务能力插件化”：编辑器、资源树、文件管理、工作台、设置、诊断和 AI 均是可替换业务包。最小可信核心承载这些业务运行所需的身份、权限与生命周期。

```mermaid
flowchart TB
  subgraph Client[客户端]
    Workbench[Workbench 插件：桌面 / Dock / 布局]
    Explorer[Resource Explorer 插件]
    Files[File Manager 插件]
    Editor[Editor 插件]
    Terminal[Terminal / AI / Browser 插件]
    Runtime[插件运行时：独立 WebView / Worker / generation]
    Broker[核心 Broker：权限 / 服务注册 / 文档 / 任务]
    Host[原生宿主：窗口 / 凭证库 / 签名更新 / OS 适配]
    Transport[连接代理：HTTPS / 控制 WSS / 数据通道]
    Workbench & Explorer & Files & Editor & Terminal --> Runtime
    Runtime --> Broker
    Broker --> Host
    Broker --> Transport
  end
  subgraph Server[服务器]
    Gateway[HTTPS Gateway：设备认证 / 限流 / 协议 / 审计]
    ServerBroker[服务 Broker：授权 / 资源句柄 / 任务]
    Services[业务插件：Files / PTY / Docker / Nginx / Agent]
    Executor[受限执行器与 OS / Docker 适配]
    Gateway --> ServerBroker --> Services --> Executor
  end
  Transport --> Gateway
```

### 客户端核心

| 模块 | 负责 | 对业务插件暴露 |
| --- | --- | --- |
| Identity / Credentials | 设备密钥、TLS 信任、会话刷新与撤销 | 授权后的连接句柄，不暴露私钥或管理密钥 |
| Plugin Manager | 安装、校验、依赖解析、启停、版本切换 | 插件状态、安装结果、更新事件 |
| Permission Broker | 窗口身份、资源范围、授权传播 | 受限 SDK 请求与结构化拒绝 |
| Connection Broker | 每台服务器的连接、诊断、控制与数据连接池 | serverId / ConnectionHandle / 能力列表 |
| Task Broker | 上传、下载、导入、后台命令等任务 | TaskHandle、进度、取消、重新关联 |
| Document Store | 文本、修订、编辑操作、恢复日志、保存冲突 | DocumentHandle、快照与变更事件 |
| View Registry / Window Host | 创建、聚焦、移动、缩放与恢复窗口 | ViewHandle；视图内部业务由插件渲染 |
| Event Broker | 带作用域的订阅、序号、确认与背压 | 可取消订阅，不提供无限制全局事件广播 |
| Update / OS Adapters | 宿主签名更新、剪贴板、文件选择、拖放 | 声明式受限操作，不提供通用 Shell |

核心不包含文件列表、编辑器组件、容器表格或模型对话 UI。核心修改通过应用升级发布；JS 业务插件更新通过插件包发布。

## 2. UI 容器与进程

### 首版容器

- 每个 UI 插件实例有独立 WebView 身份、`instanceId` 和 `generation`。
- 首版可使用独立原生窗口，保证权限与生命周期明确；视图注册表保留将来停靠式容器的抽象。
- 原生子 WebView 停靠需要在 M0 验证裁剪、焦点、缩放、拖放和平台 API 稳定性，不能让布局愿望替代权限隔离。
- 资源树服务提供 DTO；文件管理器可以在自身界面渲染资源树，不必把另一个插件的 DOM 嵌入自身。

### 非 UI 运行时

- UI 计算放入专属 Worker；可复用的插件服务运行在 Extension Host，受看门狗和消息大小限制。
- 需要真正终止 CPU / 内存失控代码时使用受限进程或 WASM 运行时；Web Worker 不是通用 OS 沙箱。
- 服务端业务通过 Broker RPC 调用。P0 先把现有 Rust 能力放到独立服务接口；WASM / sidecar 动态装载通过后续兼容测试启用。
- 服务端 sidecar 的重启、文件系统、用户身份、网络与进程权限必须由宿主管理；普通插件不能直接请求宿主 root Shell。

## 3. 插件间通信与服务注册

资源管理器、文件管理器和编辑器不相互导入 React 组件或源码。

```mermaid
sequenceDiagram
  participant User as 用户
  participant Files as 文件管理插件
  participant Broker as 核心服务代理
  participant Editor as 编辑器插件
  participant Docs as 文档服务
  User->>Files: 打开文件
  Files->>Broker: commands.execute(editor.open, ResourceRef)
  Broker->>Broker: 验证调用链、资源权限、版本
  Broker->>Editor: 激活插件并打开视图
  Editor->>Docs: documents.open(ResourceRef)
  Docs-->>Editor: DocumentHandle + revision + snapshot
  Note over Editor,Docs: 编辑器重载后用句柄重新关联，缓冲不随 UI 销毁
```

服务注册键为 `(serviceId, majorVersion)`；消费者声明版本范围，核心注入代理。需要跨进程传递的数据必须符合契约，不能传递函数、DOM、平台路径对象或 Monaco 实例。

跨插件请求保留不可伪造的调用链。有效权限按原始调用者、经过的服务授权和服务端授权取交集。高权限服务不能无条件替低权限插件执行操作；提升权限必须有单独的用户授权和短期委托句柄。

## 4. 文档、资源与任务模型

### 资源

`ResourceRef = {serverId, resourceId, uri, revision?}`。核心以 serverId + resourceId 验证权限；URI 用于标识和展示，不是权限凭据。服务端路径句柄防止目录越界、符号链接绕过与跨服务器重用。

本机文件 URI、Windows 路径与 Linux 远端路径使用独立转换器。文件名不做会改变 Linux 名称的 Unicode 规范化；P0 明确支持 UTF-8 名称，非 UTF-8 名称的无损传递另立 P1 规范。

### 文档

- 同一工作区、同一资源默认共享 DocumentHandle，多视图保持内容一致；刻意创建工作副本时分配新 documentId。
- 文档模型、修改状态、恢复日志由核心持有；编辑器只持有视图状态和受限文档代理。
- 编辑位置统一使用 UTF-16 code unit；文件与网络传输使用原始字节，编码与换行元数据显式保存。
- 保存使用期望 revision / SHA-256 和原子替换；失败或冲突保留缓冲。文件修改通知不得静默覆盖用户未保存内容。
- 恢复日志位于应用私有目录并保护敏感内容；容量、保留时间、清理和加密密钥管理在 M1 实现并测试。

### 任务与会话

- Task Broker 创建任务；拥有任务的是用户 / 设备 / 工作区，不是插件 WebView。
- UI 关闭默认解除视图订阅；取消任务、关闭 PTY、结束 AI 作业是显式操作。
- 任务状态：`queued → running → succeeded | failed | cancelled`，网络中断可显示 `reconnecting`，不能把未知结果标为失败后自动重跑。
- 下载 / 上传队列和任务检查点持久化。浏览器 TCP 流不可恢复字节流，只能重新建立连接；不能假装所有流都可断点续传。

## 5. 连接与安全边界

- 公网仅提供 `/v2/*` 协议；管理页仍仅绑定服务器回环地址。
- 原生核心持有 TLS、设备密钥和访问令牌；UI 插件无直接网络权限，按授权调用代理。
- 每个插件 WebView 仅暴露自身 Broker 入口，拒绝通用 Tauri 文件、进程、HTTP 和 Shell 命令。
- 认证对话框、证书与权限提示由可信宿主呈现；插件不能绘制在可信安全层之上。
- Browser 的远端页面放在无插件 IPC 的独立视图；出口由 Broker 配置。代理失败不得直接请求目标网站。
- Tauri capability 不替代业务权限，前端隐藏按钮不替代服务端检查。第三方插件的服务端身份不能自行指定。

## 6. 热重载的资源所有权

| 对象 | 所有者 | 插件重载后的行为 |
| --- | --- | --- |
| UI DOM、React Root、局部 Worker | 插件实例 | 销毁并重建 |
| 光标、选区、滚动和树展开状态 | 插件快照 / 核心视图存储 | 根据 stateVersion 恢复 |
| 未保存文本、undo 数据契约 | Document Store | 保留并重新关联 |
| 文件传输、PTY、AI 服务端任务 | Task / Connection Broker | 继续运行，重新订阅 |
| 凭证、证书信任与设备身份 | 原生核心 | 插件不能读取或覆盖 |
| 旧实例的回调与事件 | generation 作用域 | 切换后拒绝，不进入新视图 |

插件无法提供安全快照或任务不能脱离进程存活时，应报告“需要重启该插件/服务”或推迟升级，不能宣称无损热更新。

## 7. 建议代码布局（实现阶段）

```text
v2/
  apps/desktop/src-tauri/        Rust 最小可信宿主
  apps/desktop/shell/            启动与恢复所需的最小页面
  crates/client-kernel/          权限、连接、任务、文档与插件管理
  crates/server-gateway/         HTTPS / 设备认证 / 协议
  crates/server-broker/          服务注册、授权与任务调度
  crates/protocol/               Rust DTO，基于协议 schema 生成或校验
  packages/contracts/            当前已提供的 TypeScript 类型草案
  packages/plugin-sdk/           仅公开 SDK，禁止导入宿主内部模块
  packages/plugin-devtools/      独立运行、mock、打包与联调
  plugins/{workbench,resources,files,editor,terminal,...}/
  services/{files,pty,containers,nginx,agent,...}/
  protocol/                     版本化 schema、示例和兼容测试
```

上面除当前仓库已有设计与类型文件外，都是规划目录；不代表宿主、SDK 或服务插件已完成。

## 8. v1 迁移

1. 先保留 v1，建立只读 `LegacyV1Adapter`，将旧响应转换为 v2 DTO。
2. v1 不支持设备撤销、细粒度权限或统一任务时，能力列表标记为不支持；禁止由适配器伪造支持。
3. 先迁移资源浏览与文件只读，再迁移编辑、传输与 Terminal，最后迁移系统操作和 AI。
4. 使用显式导入将服务器配置交给核心；凭证重新录入或通过用户授权迁移，插件不能扫描旧存储。
5. 完成双平台 Release 与回退测试后，才把 v2 设置为默认客户端。
