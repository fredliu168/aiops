# 独立插件开发切片

此处是清单示例，不是已打包插件。当前可以运行的检查命令见 [设计入口](../../README.md)。

| 包 | 自己负责 | 依赖 |
| --- | --- | --- |
| resource-explorer | 资源树、选择与展开状态 | 资源服务 DTO |
| remote-files-provider | 远端文件资源的解析与子节点 | 核心受限文件代理 |
| file-manager | 列表 / 图标视图、目录、选择、搜索与传输界面 | 资源、文件、文档代理 |
| text-editor | 文本编辑、选区、视图状态 | 核心文档服务 |

开发目标：每个包单独依赖 SDK、独立测试和构建，不导入其他插件源码；宿主不因新增业务插件而重新编译。

未来 SDK 工具链的开发流程（**以下 CLI 尚未实现**）：

```text
plugin create → plugin dev（mock Broker 或真实宿主）
→ plugin test → plugin build → plugin pack → plugin sign
→ 宿主校验与安装 → Release 实例激活 / 热更新 / 回滚
```

可编译的 [跨插件调用示例](../plugin-flow.ts) 展示 ResourceRef → DocumentHandle → 保存的关系；没有执行服务器命令或修改真实文件。
