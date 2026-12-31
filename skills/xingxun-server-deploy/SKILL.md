---
name: xingxun-server-deploy
description: 从 fredliu168/aiops 的 Linux amd64 Docker 发布包部署星巡 AIOps 服务端，支持 SSH 远程安装、离线导入、保留数据升级、健康检查、连接排障和回滚。用于实际主机部署或生成部署方案。发布 GitHub Release、桌面客户端打包及 Windows 服务端安装不在此范围。
---

# 星巡服务端部署

## 确定目标与现状

- 先区分只读检查、编写方案、新装、升级和回滚。只对用户指定且授权的主机执行相应操作。缺少目标时询问 SSH 主机别名或目标环境，不默认部署到开发机。已授权的同一操作无需重复确认。
- 在目标机检查主机名、`uname -sm`、`docker context show`、`docker info --format '{{.OSType}}/{{.Architecture}}'`、磁盘空间、端口和 `docker ps -a`。检查 Docker 实际端点，确保绑定目录与健康检查位于同一台主机。此流程按标准 Linux x86_64 Docker 配置设计。遇到 ARM64、远程 Docker 上下文、用户映射或权限不匹配，先解决兼容性，避免直接套用 UID 或强制加载。
- 查找同名容器、已有目录、Compose 或系统服务。遇到已有部署先核对管理方式与挂载，保留其配置。只读诊断不下载或导入镜像、不重启。不要输出完整环境变量、密钥或未脱敏日志。
- 下文命令用目标机同一 Bash 会话执行。将本 Skill 的 [检查脚本](scripts/check.sh) 放在目标机私有临时目录，用 `check` 变量存其绝对路径。若已在目标机，可直接引用脚本。只清理由本次任务创建的临时文件。

## 取得正确的镜像

优先使用用户指定的版本或离线包。未指定时列出 [项目 Releases](https://github.com/fredliu168/aiops/releases)，按发布时间选最新的正式 `server-linux-YYYYMMDD.N`，同时核对镜像和校验附件。仓库 Latest 可能是桌面版。旧 `server-v1.1` 使用不同文件名和镜像标签，按该版说明操作。私有仓库可在已有 GitHub 权限的机器下载再传输，无需在服务器保存 GitHub 令牌。

```bash
repo=fredliu168/aiops
gh api --paginate "repos/$repo/releases?per_page=100" --jq '.[] | select(.draft == false and .prerelease == false and (.tag_name | test("^server-linux-[0-9]{8}[.][0-9]+$"))) | [.published_at,.tag_name,([.assets[].name] | join(","))] | @tsv' | sort -r
```

选定并设置 `tag`，在下载机执行以下命令。离线时用已有文件，确保它们来自同一可信版本。

```bash
bundle=$(mktemp -d)
archive=xingxun-aiops-linux-amd64.tar.gz
gh release download "$tag" -R "$repo" -D "$bundle" -p "$archive" -p "$archive.sha256" -p linux-image.md
```

在目标机设置实际的 `bundle`、`archive`、`tag`。核对随包说明和版本，已有同标签镜像时先记录镜像 ID 和修订号。校验失败立即停止。仅在已获部署授权时导入。

```bash
image="xingxun-aiops:$tag"
bash "$check" archive "$bundle" &&
docker load -i "$bundle/$archive" &&
docker image inspect "$image" --format '{{.Os}}/{{.Architecture}} {{.Id}} {{index .Config.Labels "org.opencontainers.image.revision"}}'
```

确认导入输出包含预期标签，架构为 `linux/amd64`，修订号与目标提交一致。在线时用 `gh api "repos/$repo/commits/$tag" --jq .sha` 核对。离线缺少可信提交信息时说明验证范围。已有实例若镜像 ID、配置和健康状态均符合目标，无需重建。

## 首次安装

仅在目录、容器名和端口均未占用时执行。下例使用默认路径和端口，按用户选择调整。任一步失败即停止，保留现场，不对已有目录递归改权限。

```bash
instance="$HOME/.local/share/xingxun"
port=8010
(
  set -eu
  umask 077
  mkdir -p "$(dirname "$instance")"
  mkdir "$instance"
  mkdir "$instance/data"
  openssl rand -hex 32 > "$instance/key"
  sudo chown 65532:65532 "$instance/data" "$instance/key"
)
```

### 运行标准容器

```bash
docker run -d --name xingxun-aiops --restart unless-stopped \
  --read-only --cap-drop ALL --security-opt no-new-privileges \
  --tmpfs /tmp:rw,nosuid,nodev,mode=1777 \
  -p "127.0.0.1:$port:8010" \
  --mount "type=bind,src=$instance/data,dst=/data" \
  --mount "type=bind,src=$instance/key,dst=/run/secrets/api-key,readonly" \
  "$image"
```

## 保留数据升级与回滚

1. 先导入和核对新镜像。记录旧镜像 ID、重启策略、卷、数据和密钥路径、端口、网络、配置来源及原健康状态。自定义实例沿用原部署定义。未授权停机时先说明影响并确认窗口。备份前核对可用空间与恢复路径。
2. 标准实例使用原有 `instance` 和 `port`。为每次操作创建唯一标识。确认备份目录和备用容器名不存在。先停机保持 SQLite 一致，再备份整个目录，包含隐藏文件和密钥。挂载在其他位置的状态需单独备份。

```bash
stamp=$(date -u +%Y%m%dT%H%M%SZ)
backup="$instance.backup-$stamp"
old="xingxun-aiops-previous-$stamp"
docker stop xingxun-aiops &&
sudo cp -aT -- "$instance" "$backup" &&
sudo diff -qr -- "$instance" "$backup" &&
docker rename xingxun-aiops "$old"
```

3. 备份、验证或改名失败时停止升级，核对实际容器名，恢复原先运行的服务。成功后复用原目录和密钥，执行“运行标准容器”并验证。保留旧容器和备份，避免两个实例同时写同一目录。
4. 回滚时核对所选备份和旧容器归属，停止新版并改成唯一的失败实例名。若版本迁移了数据库或兼容性未知，先保留当前目录，确认恢复点及新增数据处理方式后，将停机备份复制到空出的原路径。不能直接覆盖新数据。恢复旧容器原名并启动，重新验收。恢复失败停止反复切换，报告现状和恢复路径。

## 验收与交付

运行 `bash "$check" health "$port"`。检查运行中容器的镜像 ID、端口绑定、重启次数和 Docker 健康状态。HTTP 200 且正文为 `ok` 只说明服务就绪。按用户需要单独验证 SSH 转发和客户端登录。若失败，检查容器退出原因、最近 80 行日志、密钥文件格式、UID 65532 对数据目录的写权限及端口冲突。勿通过开放公网、特权模式或重置密钥绕过错误。

从客户端使用 `ssh -NT -o ExitOnForwardFailure=yes -L 127.0.0.1:18010:127.0.0.1:8010 user@server`，按实际主机和端口替换。星巡桌面或音乐客户端填 `http://127.0.0.1:18010`，不加 `/v1`。密钥为服务器上 `$instance/key` 中的 64 位十六进制值，只告知授权用户文件位置和私下读取方式。

交付时列出目标、版本、实际变更、验证结果、连接地址、备份位置及回滚入口。明确区分已执行、只生成方案和未验证的部分。
