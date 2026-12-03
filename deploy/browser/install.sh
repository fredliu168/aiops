#!/bin/sh
# Run as root on the Linux host running the api-ssh system service.
set -eu
cd "$(dirname "$0")"
docker build -t api-ssh:interactive-browser .
install -m 0700 session.sh /opt/api-ssh/browser-session.sh
assets=/opt/api-ssh/file-viewer/remote-vnc
mkdir -p "$assets"
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
docker run --rm --entrypoint tar api-ssh:interactive-browser -chf - -C /usr/share/novnc core vendor -C /usr/share/doc/novnc copyright > "$tmp"
tar -xf "$tmp" -C "$assets"
