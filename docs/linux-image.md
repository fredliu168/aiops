# 星巡 AIOps 服务端 · Linux amd64

适用于 x86_64 Linux 主机和标准 Docker Engine。下载同一版本的 `xingxun-aiops-linux-amd64.tar.gz` 和 `.sha256` 文件，放在同一目录。无需安装 Rust、Node.js 或 FFmpeg。以下命令在服务器的同一个 Bash 终端中执行，需要 Docker 权限、OpenSSL、curl 7.71 或更新版本及 sudo。

## 1. 校验并导入

```bash
archive=xingxun-aiops-linux-amd64.tar.gz
sha256sum --check "$archive.sha256" && docker load -i "$archive"
```

确认显示 `OK`。把下一行的版本改成发布页标签，核对它与导入输出的镜像名称一致。校验失败请停止并重新下载。

```bash
image=xingxun-aiops:server-linux-20261231.2
instance="$HOME/.local/share/xingxun"
docker image inspect "$image" --format '{{.Os}}/{{.Architecture}} {{index .Config.Labels "org.opencontainers.image.revision"}}'
```

## 2. 首次部署

已有实例请直接看文末升级步骤。新实例使用独立的数据目录和随机密钥。下列命令遇到已有目录会停止，避免覆盖密钥。

```bash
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

## 3. 启动和检查

```bash
docker run -d --name xingxun-aiops \
  --restart unless-stopped \
  --read-only --cap-drop ALL --security-opt no-new-privileges \
  --tmpfs /tmp:rw,nosuid,nodev,mode=1777 \
  -p 127.0.0.1:8010:8010 \
  --mount "type=bind,src=$instance/data,dst=/data" \
  --mount "type=bind,src=$instance/key,dst=/run/secrets/api-key,readonly" \
  "$image"
curl -fsS --retry 15 --retry-delay 1 --retry-all-errors --max-time 3 http://127.0.0.1:8010/health
```

返回 `ok` 表示服务就绪。若失败，运行 `docker logs --tail 80 xingxun-aiops`，检查端口占用、密钥格式及 UID 65532 对数据目录的写权限。容器内的工作目录为 `/data`，文件保存在宿主机的 `$instance/data`。

## 4. 从客户端连接

服务器只在本机回环地址开放服务。在客户端电脑上执行下列命令，把 `user@server` 换成服务器的 SSH 账号和地址，保持终端打开。

```bash
ssh -NT -o ExitOnForwardFailure=yes -L 127.0.0.1:18010:127.0.0.1:8010 user@server
```

在星巡桌面端添加服务器，或在星巡音乐中选择「连接 AIOps」。地址填写 `http://127.0.0.1:18010`，不加 `/v1`。在服务器的私密终端用 `sudo cat "$instance/key"` 查看 64 位十六进制连接密钥。持有密钥的人可以在容器中执行命令。只向可信用户提供密钥，切勿把密钥发到公开日志或将 HTTP 端口暴露到公网。

## 升级与回滚

先按第 1 步导入新版。以下示例仅适用于按本说明创建的实例，自定义部署请保留原有挂载、环境变量和端口。停机备份前确认磁盘空间充足，并确认没有同名的旧容器或备份。

```bash
docker stop xingxun-aiops &&
sudo cp -a "$instance" "$instance.backup-$(date +%Y%m%d-%H%M%S)" &&
docker rename xingxun-aiops xingxun-aiops-previous
```

全部成功后执行第 3 步，用新镜像重建容器，复用原密钥和数据。若备份失败，用 `docker start xingxun-aiops` 恢复原服务。验证新版前请保留旧容器、旧镜像和备份。

如需回滚，先停止新版并将其改名为 `xingxun-aiops-failed`，保留升级后写入的数据。若数据库已迁移，先将当前实例目录移到其他位置，再用 `sudo cp -a` 把停机备份恢复到原路径。最后执行以下命令并重新检查健康状态。

```bash
docker rename xingxun-aiops-previous xingxun-aiops && docker start xingxun-aiops
curl -fsS --retry 15 --retry-delay 1 --retry-all-errors --max-time 3 http://127.0.0.1:8010/health
```
