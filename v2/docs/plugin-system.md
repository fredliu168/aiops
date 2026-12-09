# 插件包、SDK 与热重载

## 1. 插件类型

| kind / runtime | 位置 | 发布与隔离 |
| --- | --- | --- |
| `ui / webview` | 客户端 | 独立 UI 容器，包内 JS / CSS / 资源，受限 Broker |
| `worker / worker` | 客户端 | 无 DOM 的服务或资源提供者，受限扩展宿主 |
| `server / wasi` | 服务端，P1 | WASM Component，显式宿主导入与资源句柄 |
| `server / sidecar` | 服务端，P1 | 签名进程包，限定平台与执行账号，JSON-RPC stdio |

Tauri 原生插件和宿主原生库由宿主发行包管理。动态业务包不得通过本机 DLL / dylib 获得核心进程权限。

## 2. 包与清单

建议扩展名 `.xplugin`，本质是受限 ZIP：

```text
plugin.json
integrity.json
signature.json
client/ 或 server/ 的编译产物
assets/
```

- `plugin.json` 遵循 [manifest schema](../protocol/plugin-manifest.schema.json)，包含 id、版本、runtime、入口、引擎范围、贡献项、权限、服务依赖及状态版本。
- 示例中的 `dist/index.js` 是未来构建输出位置，示例清单本身不是可安装发行包。
- 包内路径必须相对根目录；拒绝绝对路径、`.` / `..`、反斜杠、URL scheme、符号链接、硬链接、重复条目及大小超限。规范化后仍须检查根目录包含关系。
- integrity 包含所有负载文件的相对路径、字节数、SHA-256，排除 `integrity.json` / `signature.json` 本身。清单也是被校验的负载文件。
- signature 对 `UTF8("xingxun.plugin.v2") || 0x00 || JCS(integrity)` 使用 Ed25519 签名；JCS 按 RFC 8785。使用成熟库，不自行实现规范化或签名。
- 发布者公钥、信任根、撤销信息与版本回滚策略由核心管理；插件不能自签后自动获得信任。
- 开发包可在显式开发模式下由本机工作区加载，带 `dev.` 命名空间和开发标记；发行环境不接受任意远程 JS URL。

P0 默认包总展开大小上限为 100 MiB，单文件 32 MiB；大型可选资源采用单独、签名的资源包。数值在 M0 测量后冻结。

## 3. 清单中的权限

权限目录至少包含：

- `resources.read`、`fs.list`、`fs.read`、`fs.write`、`fs.delete`、`transfer.create`。
- `documents.read`、`documents.edit`、`documents.save`。
- `terminal.create`、`terminal.attach`、`containers.read`、`containers.manage`、`system.manage`。
- `browser.open`、`commands.register`、`views.open`、`settings.read`、`settings.write`。

权限声明是请求，不是授权。有效范围为：

```text
清单声明 ∩ 用户批准 ∩ 核心策略 ∩ 调用链范围 ∩ 服务端设备权限
```

文件范围由核心映射为授权的工作区根、用户选择句柄和服务器集合。插件声明 `selected` 不等于可以伪造任意 serverId。

新增权限需要重新确认；已撤销权限立即失效。插件没有 `secrets.read`；需要认证的工具使用受限 credentialHandle，由核心或服务端完成认证。

## 4. SDK 与服务边界

- 插件仅依赖 `@xingxun/plugin-sdk` 与公开 contracts。
- SDK 为强类型代理；运行时对消息仍执行 schema、大小、权限和 generation 校验，TypeScript 类型不构成安全边界。
- 服务注册使用稳定的 `serviceId` 与 major 版本，例如 `xingxun.files@2`、`xingxun.resources@2`。
- 插件可以提供 Resource Provider、编辑器关联、命令、视图和受限服务；不能读取其他插件私有存储。
- 所有订阅、定时器、Worker 和视图注册都归属一个 DisposableScope；卸载时可统一回收。

建议接口：`activate(context)`、`prepareReload(reason)`、`restoreState(snapshot)`、`dispose()`。当前 [TypeScript contracts](../packages/contracts/src/index.ts) 描述了数据和生命周期，不是已实现 SDK。

## 5. 开发热重载

1. `plugin dev` 从当前包生成受限开发清单并启动本机 Vite。
2. 首次激活时验证工作区与权限，标识为开发实例；开发服务只监听回环地址并使用会话口令。
3. 组件修改可使用局部 HMR；入口、依赖或权限清单修改触发实例重启。
4. HMR 导致状态错误时回退到完整插件重载；不能因为开发方便而关闭核心权限检查。
5. 发布构建必须离线加载打包资源，不依赖开发服务器。

## 6. 发布热更新事务

```mermaid
stateDiagram-v2
  [*] --> RunningOld
  RunningOld --> Staged: 下载并验证新包
  Staged --> Quiescing: 兼容检查与权限确认
  Quiescing --> StartingNew: 保存受限状态，停止旧实例接收新写操作
  StartingNew --> Committed: 新实例恢复并通过健康检查，原子切换
  StartingNew --> RunningOld: 失败，撤销新实例与路由
  Committed --> RunningNew: 撤销旧 generation，回收旧实例
  RunningNew --> [*]
```

关键行为：

- 下载与验证不影响正在运行的旧实例。
- 旧实例在提交前保持可回退；未保存内容以 DocumentHandle 为准，而非仅依赖插件主动返回文本。
- snapshot 包含 `stateVersion`，大小限制 1 MiB；大文本、终端回放和传输数据只保存核心句柄。
- 新实例在 ready 前仅能恢复状态和执行获准读取；不得重复执行之前的写操作。
- 健康检查默认 10 秒；恢复失败保留旧版本和明确错误。若插件只能停机迁移，显示这一限制并延后升级。
- 切换后旧 generation 的 RPC、事件与回调被拒绝。不能只移除 DOM 而保留后台事件继续写入。
- 权限扩大、状态迁移不可逆、后台服务无法恢复时，允许报告需重启或用户处理，不提供虚假的“全部无损热更新”承诺。

## 7. 三个必须通过的场景

### 编辑器

输入未保存文本 → 更新编辑器插件 → 新视图恢复相同 DocumentHandle、文本、选区和脏状态 → 保存仍按旧 revision 检查冲突。

### 文件管理器

开始上传大文件 → 切换另一目录 → 重载插件 → 上传按任务原目标继续，进度和速度恢复；刷新不能把窗口跳回根目录。

### 资源管理器

注册多个服务器和 Docker Provider → 更新其中一个 Provider → 只有该 provider 的节点更新；其他节点、展开和选择状态保留。提供者断开必须显示原因，不能把错误当成空目录。

## 8. 开发者工具与发布约束

M1 提供脚手架、SDK 文档、mock Broker、协议检查、权限检查、打包、签名、检查包内容和 Release 安装测试。CI 分别验证插件本身以及其支持的最小 / 最新宿主 API。

市场分发、自动批准发布者和自动拉取第三方插件属于 P2；首版只支持明确选择并验证的插件包。
