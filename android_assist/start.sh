#!/bin/sh
# Start just the phone assistance relay. Keep credentials out of the app and distribution.
set -eu
cd "$(dirname "$0")"
if [ -z "${ASSIST_KEY:-}" ]; then
    umask 077
    config="${XDG_CONFIG_HOME:-$HOME/.config}/xingxun-assist"
    mkdir -p "$config"
    if [ ! -e "$config/key" ]; then
        key=$(openssl rand -hex 32)
        (set -C; printf '%s\n' "$key" > "$config/key")
    fi
    ASSIST_KEY=$(cat "$config/key")
    export ASSIST_KEY
    printf '协助密钥保存在 %s/key，请仅交给协助人。\n' "$config"
fi

case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) platform=linux-amd64 ;;
    Linux-aarch64|Linux-arm64) platform=linux-arm64 ;;
    Darwin-arm64) platform=macos-arm64 ;;
    *) platform=other ;;
esac
program="./bin/$platform/xingxun-assist"
if [ -x "$program" ]; then
    exec "$program"
fi
if [ -f relay/Cargo.toml ]; then
    exec cargo run --release --locked --manifest-path relay/Cargo.toml
fi
echo '未找到对应的中转程序，请检查安装包和执行权限。' >&2
exit 1
