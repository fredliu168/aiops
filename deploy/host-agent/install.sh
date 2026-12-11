#!/usr/bin/env bash
set -euo pipefail
if [[ $EUID != 0 || $# != 1 ]]; then
  echo 'Usage: sudo bash install.sh RUN_AS_USER' >&2
  exit 1
fi
user=$1
uid=$(id -u -- "$user")
gid=$(id -g -- "$user")
[[ $uid != 0 ]] || { echo 'Specify a non-root user' >&2; exit 1; }
source_dir=$(cd -- "$(dirname -- "$0")" && pwd)
install -d -m 0755 /opt/xingxun-host-agent
install -d -o root -g "$gid" -m 0750 /run/xingxun-host-agent
install -m 0644 "$source_dir/agent.py" /opt/xingxun-host-agent/agent.py
install -m 0644 "$source_dir/configure.py" /opt/xingxun-host-agent/configure.py
if [[ ! -e /etc/xingxun-host-agent.json ]]; then
  printf '{"uid":%s,"gid":%s,"socket":"/run/xingxun-host-agent/control.sock","nginx_directory":"/etc/nginx/conf.d"}\n' "$uid" "$gid" >/etc/xingxun-host-agent.json
  chmod 0600 /etc/xingxun-host-agent.json
fi
install -m 0644 "$source_dir/xingxun-host-agent.service" /etc/systemd/system/xingxun-host-agent.service
printf 'd /run/xingxun-host-agent 0750 root %s -\n' "$gid" >/etc/tmpfiles.d/xingxun-host-agent.conf
systemctl daemon-reload
systemctl enable --now xingxun-host-agent
echo 'Mount /run/xingxun-host-agent into the application container and set HOST_AGENT_SOCKET=/run/xingxun-host-agent/control.sock'
