#!/usr/bin/env bash
# Read-only checks for the versioned Linux Docker release.
set -euo pipefail
fail() { echo "$*" >&2; exit 1; }
case "${1:-}" in
  archive)
    [[ $# == 2 ]] || fail "usage: check.sh archive DIRECTORY"
    cd -- "$2"
    file=xingxun-aiops-linux-amd64.tar.gz
    [[ -s $file && -s $file.sha256 ]] || fail "缺少镜像或校验文件"
    # Check only the expected file, never other paths from a checksum list.
    expected=$(cat "$file.sha256")
    [[ $expected =~ ^([0-9a-f]{64})[[:space:]][\ *]xingxun-aiops-linux-amd64\.tar\.gz$ ]] || fail "校验文件格式或文件名不匹配"
    printf '%s  %s\n' "${BASH_REMATCH[1]}" "$file" | sha256sum -c -
    gzip -t "$file"
    ;;
  health)
    port=${2:-8010}
    [[ $# -le 2 && $port =~ ^[1-9][0-9]{0,4}$ ]] && ((port <= 65535)) || fail "端口应在 1 到 65535 之间"
    for attempt in {1..30}; do
      if result=$(curl -q --noproxy '*' -fsS --max-time 3 -w ':%{http_code}' "http://127.0.0.1:$port/health" 2>/dev/null) && [[ $result == ok:200 ]]; then
        echo "127.0.0.1:$port/health HTTP 200 ok"
        exit 0
      fi
      if (( attempt < 30 )); then sleep 1; fi
    done
    fail "健康检查失败，请核对端口、容器状态及日志"
    ;;
  *) fail "usage: check.sh archive DIRECTORY | health [PORT]" ;;
esac
