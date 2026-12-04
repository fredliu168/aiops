#!/bin/sh
# Build the server installation image (Rust service + Node/Playground + file viewer).
set -eu
cd "$(dirname "$0")/.."
tag="${1:-api-ssh:$(date +%Y%m%d-%H%M)}"
set -- build -t "$tag"
[ -n "${PLATFORM:-}" ] && set -- "$@" --platform "$PLATFORM"
docker "$@" .
echo "built: $tag"
echo "export: docker save $tag | gzip > api-ssh-image.tar.gz"
