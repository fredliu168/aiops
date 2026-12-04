#!/bin/sh
# Build the server installation image (Rust service + Node/Playground + file viewer).
set -eu
cd "$(dirname "$0")/.."
tag="${1:-xingxun-aiops:$(date +%Y%m%d-%H%M)}"

# CLEAN=1 builds the committed HEAD only, ignoring uncommitted working-tree changes.
if [ "${CLEAN:-0}" = "1" ]; then
  context=$(mktemp -d)
  trap 'rm -rf "$context"' EXIT
  git archive HEAD | tar -x -C "$context"
  echo "building from HEAD ($(git rev-parse --short HEAD)) in $context"
else
  context=.
  if [ -n "$(git status --porcelain 2>/dev/null)" ]; then
    echo "warning: working tree has uncommitted changes; use CLEAN=1 to build HEAD only" >&2
  fi
fi

set -- build -t "$tag"
[ -n "${PLATFORM:-}" ] && set -- "$@" --platform "$PLATFORM"
docker "$@" "$context"
echo "built: $tag"
echo "export: docker save $tag | gzip > xingxun-aiops-image.tar.gz"
