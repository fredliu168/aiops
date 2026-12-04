#!/bin/sh
# Run as root on the Linux host running the 星巡 AIOps system service.
set -eu
cd "$(dirname "$0")"
docker build -t xingxun-aiops:interactive-browser .
install -m 0700 session.sh /opt/xingxun-aiops/browser-session.sh
assets=/opt/xingxun-aiops/file-viewer/remote-vnc
mkdir -p "$assets"
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
docker run --rm --entrypoint tar xingxun-aiops:interactive-browser -chf - -C /usr/share/novnc core vendor -C /usr/share/doc/novnc copyright > "$tmp"
tar -xf "$tmp" -C "$assets"
