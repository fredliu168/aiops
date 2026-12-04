#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 ]] || { echo '使用 sudo bash install.sh'; exit 1; }
cd "$(dirname "$0")"
root=/opt/xingxun-aiops
name=xingxun-aiops
backup=xingxun-aiops-before-nginx-fix
for command in docker nsenter; do command -v "$command" >/dev/null; done
[[ -f $root/secrets/api-key ]]
docker inspect "$name" >/dev/null
! docker inspect "$backup" >/dev/null 2>&1 || { echo "备份容器 $backup 已存在"; exit 1; }
image=$(docker inspect -f '{{.Image}}' "$name")
docker_cli=$(command -v docker)
install -d -m 0755 "$root/host-bin"
cat > "$root/host-bin/host-run" <<SCRIPT
#!/bin/sh
exec /usr/local/bin/docker run --rm -i --privileged --pid=host --network=host --user 0:0 \\
  --mount type=bind,src=/,dst=/host \\
  --entrypoint /usr/sbin/chroot $image /host /usr/bin/nsenter -t 1 -m -u -i -n -p -- "\$@"
SCRIPT
# The terminal helper must allocate its own PTY.
cat > "$root/host-bin/host-shell" <<SCRIPT
#!/bin/sh
exec /usr/local/bin/docker run --rm -it --privileged --pid=host --network=host --user 0:0 \\
  --mount type=bind,src=/,dst=/host \\
  --entrypoint /usr/sbin/chroot $image /host /usr/bin/nsenter -t 1 -m -u -i -n -p -- /bin/bash -l
SCRIPT
for cmd in nginx systemctl; do
  printf '#!/bin/sh\nexec /host-bin/host-run %s "$@"\n' "$cmd" > "$root/host-bin/$cmd"
done
chmod 755 "$root/host-bin/"*
# Validate namespace entry before replacing the service.
docker run --rm --privileged --pid=host --user 0:0 \
  --mount type=bind,src=/,dst=/host --entrypoint /usr/sbin/chroot \
  "$image" /host /usr/bin/nsenter -t 1 -m -u -i -n -p -- /usr/sbin/nginx -t
docker stop "$name" >/dev/null
stamp=$(date +%Y%m%d-%H%M%S)
tar -czf "$root/backup-$stamp.tar.gz" -C "$root" data secrets
chmod 600 "$root/backup-$stamp.tar.gz"
docker rename "$name" "$backup"
docker update --restart=no "$backup" >/dev/null
rollback(){
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker rename "$backup" "$name"
  docker update --restart=unless-stopped "$name" >/dev/null
  docker start "$name" >/dev/null
}
trap rollback ERR
docker run -d --name "$name" --restart unless-stopped --user 0:0 --read-only \
  --cap-drop ALL --cap-add DAC_OVERRIDE --cap-add DAC_READ_SEARCH --cap-add FOWNER \
  --security-opt no-new-privileges --security-opt seccomp=unconfined \
  --tmpfs /tmp:rw,nosuid,nodev,size=256m -p 127.0.0.1:18010:8010 \
  -e FILE_ROOT=/host -e BROWSE_HOME=/host -e SHELL=/host-bin/host-shell \
  -e PLAYGROUND_DB=/data/.api-ssh/playground.sqlite3 \
  --mount type=bind,src=/,dst=/host,bind-propagation=rslave \
  --mount "type=bind,src=$root/data,dst=/data" \
  --mount "type=bind,src=$root/secrets/api-key,dst=/run/secrets/api-key,readonly" \
  --mount type=bind,src=/var/run/docker.sock,dst=/var/run/docker.sock \
  --mount "type=bind,src=$docker_cli,dst=/usr/local/bin/docker,readonly" \
  --mount "type=bind,src=$root/host-bin,dst=/host-bin,readonly" \
  --mount "type=bind,src=$root/host-bin/nginx,dst=/usr/sbin/nginx,readonly" \
  --mount "type=bind,src=$root/host-bin/systemctl,dst=/usr/bin/systemctl,readonly" "$image"
sleep 3
docker exec "$name" node -e 'fetch("http://127.0.0.1:8010/health").then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))'
docker exec "$name" docker image ls
docker exec "$name" /host-bin/host-run /bin/sh -c 'id; hostname'
docker exec "$name" /usr/sbin/nginx -t
trap - ERR
echo 'Nginx 校验与重载通道已修复。刷新页面后使用 Nginx 配置管理。'
