#!/usr/bin/env bash
# Usage: sudo bash install-https.sh IP ARCHIVE CERT KEY [RUN_AS_USER]
set -euo pipefail
if [[ $EUID != 0 || $# -lt 4 || $# -gt 5 ]]; then
  echo '用法：sudo bash install-https.sh 内网IP 镜像文件 证书 私钥 [运行用户]' >&2
  exit 1
fi
server_ip=$1
archive=$2
cert=$3
key=$4
run_user_args=()
run_uid=65532
run_gid=65532
if [[ $# == 5 ]]; then
  if [[ -z $5 ]] || ! run_uid=$(id -u -- "$5") ||
    ! run_gid=$(id -g -- "$5") || ! run_groups=$(id -G -- "$5"); then
    echo "无法解析运行用户：$5" >&2
    exit 1
  fi
  if [[ $run_uid == 0 ]]; then
    echo '运行用户必须是非 root 用户。' >&2
    exit 1
  fi
  run_user_args=(--user "$run_uid:$run_gid")
  read -r -a groups <<< "$run_groups"
  for gid in "${groups[@]}"; do
    if [[ $gid != "$run_gid" ]]; then
      run_user_args+=(--group-add "$gid")
    fi
  done
fi
port=7906
security_args=(--security-opt no-new-privileges)
if [[ ${SECCOMP_COMPAT:-0} == 1 ]]; then
  echo '已启用兼容模式：关闭本容器的 seccomp 系统调用过滤。'
  security_args+=(--security-opt seccomp=unconfined)
fi
root=/opt/xingxun-aiops
tag=xingxun-aiops:02d5a35
name=xingxun-aiops
config=/etc/nginx/conf.d/xingxun-aiops.conf
[[ $server_ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || { echo '需要 IPv4 地址'; exit 1; }
for file in "$archive" "$cert" "$key"; do test -r "$file"; done
command -v docker >/dev/null
docker info >/dev/null
if ! command -v nginx >/dev/null || ! command -v openssl >/dev/null; then
  command -v apt-get >/dev/null
  apt-get update
  apt-get install -y nginx openssl
fi
match=$(openssl x509 -in "$cert" -checkip "$server_ip" -noout)
if [[ $match != *"does match certificate"* ]]; then
  echo "证书与部署 IP 不匹配：$server_ip" >&2
  exit 1
fi
openssl x509 -in "$cert" -checkend 0 -noout
[[ $(openssl x509 -in "$cert" -pubkey -noout) == "$(openssl pkey -in "$key" -pubout)" ]] || { echo '证书和私钥不匹配'; exit 1; }
if docker inspect "$name" >/dev/null 2>&1 || [[ -e $config ]]; then
  echo '检测到同名部署，请先检查现有容器和 Nginx 配置。本脚本用于首次安装。' >&2
  exit 1
fi
for used_port in 7906 18010; do
  if ss -H -ltn | awk '{print $4}' | grep -Eq ":${used_port}$"; then
    echo "端口 $used_port 已占用" >&2
    exit 1
  fi
done
install -d -m 0755 "$root" "$root/data"
install -d -m 0700 "$root/secrets" "$root/certs"
install -m 0644 "$cert" "$root/certs/ops.crt"
install -m 0600 "$key" "$root/certs/ops.key"
if [[ ! -e $root/secrets/api-key ]]; then
  (umask 077; openssl rand -hex 32 > "$root/secrets/api-key")
fi
chown "$run_uid:$run_gid" "$root/data" "$root/secrets/api-key"
chmod 0600 "$root/secrets/api-key"
docker load -i "$archive"
docker image inspect "$tag" >/dev/null
# Validate thread creation before creating a restarting service container.
docker run --rm --entrypoint node --cap-drop ALL "${security_args[@]}" "${run_user_args[@]}" "$tag"   -e 'const {Worker}=require("node:worker_threads"); new Worker("process.exit(0)",{eval:true})' || {
    echo '容器无法创建线程。请检查并更新 Docker、containerd 和 libseccomp，再重试。' >&2
    exit 1
  }
docker run -d --name "$name" --restart unless-stopped --read-only \
  --cap-drop ALL "${security_args[@]}" "${run_user_args[@]}" \
  --tmpfs /tmp:rw,nosuid,nodev,size=256m \
  -p 127.0.0.1:18010:8010 \
  --mount "type=bind,src=$root/data,dst=/data" \
  --mount "type=bind,src=$root/secrets/api-key,dst=/run/secrets/api-key,readonly" "$tag"
ready=false
for ((i=0;i<30;i++)); do
  if docker exec "$name" node -e 'fetch("http://127.0.0.1:8010/health").then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))' >/dev/null 2>&1; then
    ready=true
    break
  fi
  sleep 1
done
[[ $ready == true ]] || { docker logs --tail 30 "$name"; exit 1; }
cat > "$config" <<NGINX
server {
    listen 7906 ssl;
    server_name $server_ip;
    ssl_certificate $root/certs/ops.crt;
    ssl_certificate_key $root/certs/ops.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    client_max_body_size 8m;
    location / {
        proxy_pass http://127.0.0.1:18010;
        proxy_http_version 1.1;
        proxy_set_header Host \$http_host;
        proxy_set_header Origin \$http_origin;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }
}
NGINX
if ! nginx -t; then
  mv "$config" "$root/nginx-config.failed"
  echo "Nginx 配置检查失败，请检查 $root/nginx-config.failed" >&2
  exit 1
fi
systemctl enable --now nginx
systemctl reload nginx
echo "部署完成：https://$server_ip:$port"
echo "请在客户端导入并信任 rootCA.pem"
echo "查看登录密钥：sudo cat $root/secrets/api-key"
