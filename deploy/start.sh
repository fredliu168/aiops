#!/bin/sh
set -eu
cd "$(dirname "$0")"
umask 077
export KEY_FILE="$PWD/key" FILE_ROOT="/home/fred" BROWSE_HOME="/home/fred" LISTEN=127.0.0.1:18013
export PLAYGROUND_DIR="$PWD/src/playground"
if [ -z "${PLAYGROUND_NODE:-}" ]; then
  candidate=$(ls -d "$HOME"/.nvm/versions/node/v22.*/bin/node 2>/dev/null | sort -V | tail -1)
  [ -n "$candidate" ] && export PLAYGROUND_NODE="$candidate"
fi
if [ -f service.pid ] && kill -0 "$(cat service.pid)" 2>/dev/null; then
  kill "$(cat service.pid)" 2>/dev/null || true
  sleep 0.8
fi
setsid ./xingxun-aiops >service.log 2>&1 </dev/null &
i=0
while [ "$i" -lt 20 ]; do
  if curl -fsS "http://127.0.0.1:18013/health" >/dev/null 2>&1; then
    pid=$(ss -ltnp 2>/dev/null | sed -n 's/.*127\.0\.0\.1:18013.*pid=\([0-9]*\).*/\1/p' | head -1)
    [ -n "$pid" ] || pid=$(pgrep -f "$PWD/xingxun-aiops" | head -1)
    [ -n "$pid" ] && echo "$pid" > service.pid
    echo " OK (pid ${pid:-unknown})"
    exit 0
  fi
  i=$((i + 1))
  sleep 0.5
done
echo "启动失败"
tail -20 service.log || true
exit 1
