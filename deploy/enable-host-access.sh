#!/usr/bin/env bash
# Ubuntu host integration for the existing container installation.
set -euo pipefail
[[ $EUID == 0 ]] || { echo '请使用 sudo bash enable-host-access.sh'; exit 1; }
root=/opt/xingxun-aiops
old=xingxun-aiops
backup=xingxun-aiops-before-host-access
[[ -f $root/secrets/api-key && -d $root/data ]] || { echo '未找到现有密钥或数据目录'; exit 1; }
[[ -S /var/run/docker.sock ]] || { echo '未找到 Docker socket'; exit 1; }
docker inspect "$old" >/dev/null
if docker inspect "$backup" >/dev/null 2>&1; then echo "备份容器 $backup 已存在，请先检查"; exit 1; fi
cli=$(command -v docker)
[[ -x $cli ]]
# Confirm that the host Docker CLI can execute inside the modern image.
docker run --rm --security-opt seccomp=unconfined --entrypoint /usr/local/bin/docker \
  --mount "type=bind,src=$cli,dst=/usr/local/bin/docker,readonly" \
  xingxun-aiops:02d5a35 --version
stamp=$(date +%Y%m%d-%H%M%S)
docker stop "$old" >/dev/null
tar -czf "$root/backup-$stamp.tar.gz" -C "$root" data secrets
chmod 600 "$root/backup-$stamp.tar.gz"
docker rename "$old" "$backup"
docker update --restart=no "$backup" >/dev/null
rollback(){
  echo '启动失败，恢复原容器' >&2
  docker rm -f "$old" >/dev/null 2>&1 || true
  docker rename "$backup" "$old"
  docker update --restart=unless-stopped "$old" >/dev/null
  docker start "$old" >/dev/null
}
trap rollback ERR
docker run -d --name "$old" --restart unless-stopped --read-only --user 0:0 \
  --cap-drop ALL --cap-add DAC_OVERRIDE --cap-add DAC_READ_SEARCH --cap-add FOWNER \
  --security-opt no-new-privileges --security-opt seccomp=unconfined \
  --tmpfs /tmp:rw,nosuid,nodev,size=256m \
  -p 127.0.0.1:18010:8010 \
  -e FILE_ROOT=/host -e BROWSE_HOME=/host \
  -e PLAYGROUND_DB=/data/.api-ssh/playground.sqlite3 \
  --mount "type=bind,src=/,dst=/host,bind-propagation=rslave" \
  --mount "type=bind,src=$root/data,dst=/data" \
  --mount "type=bind,src=$root/secrets/api-key,dst=/run/secrets/api-key,readonly" \
  --mount type=bind,src=/var/run/docker.sock,dst=/var/run/docker.sock \
  --mount "type=bind,src=$cli,dst=/usr/local/bin/docker,readonly" \
  xingxun-aiops:02d5a35
ready=false
for ((i=0;i<30;i++)); do
  if docker exec "$old" node -e 'fetch("http://127.0.0.1:8010/health").then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))' >/dev/null 2>&1; then ready=true; break; fi
  sleep 1
done
[[ $ready == true ]]
docker exec "$old" docker image ls >/dev/null
docker exec "$old" ls /host/home >/dev/null
trap - ERR
echo '宿主机目录和 Docker 访问已启用。请刷新 HTTPS 管理页面。'
echo "原容器保留为 $backup，备份保存于 $root/backup-$stamp.tar.gz"
echo '文件管理中的 / 对应宿主机根目录。Shell 和服务器状态仍运行在容器环境。'
