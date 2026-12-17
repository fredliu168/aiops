#!/bin/sh
# Run against a disposable Rust service built with cargo build --locked.
set -eu
cd "$(dirname "$0")/.."
umask 077
work=$(mktemp -d)
cleanup() {
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    rm -rf "$work"
}
pid=
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

xcrun swiftc -swift-version 5 Sources/Network/*.swift Sources/Files/WorkspaceFiles.swift \
    Sources/Shell/TerminalConnection.swift Tools/Smoke.swift -o "$work/check"
mkdir "$work/root"
openssl rand -hex 32 > "$work/key"
cat > "$work/agent.mjs" <<'JS'
process.stdin.once('data', buffer => {
    const request = JSON.parse(buffer.toString())
    if (!request.diagnostics || request.messages.at(-1)?.text !== '检查主机') process.exit(1)
    for (const type of ['begin', 'tool', 'delta', 'done'])
        console.log(JSON.stringify({ type, name: 'server_status', text: '诊断完成' }))
})
JS
cat > "$work/docker" <<'DOCKER'
#!/bin/sh
[ "$*" = 'container ls -a --no-trunc --format {{json .}}' ] || exit 1
echo '{"ID":"a1b2c3d4e5f6","Names":"pad-sample","State":"running","Image":"demo","Status":"Up"}'
DOCKER
chmod 700 "$work/docker"
unset PLAYGROUND_DB PLAYGROUND_NODE TEST_HTTPS_URL
export FILE_ROOT="$work/root" BROWSE_HOME="$work/root" KEY_FILE="$work/key"
LISTEN=127.0.0.1:0 PLAYGROUND_DIR="$work" SHELL=/bin/sh PATH="$work:$PATH" \
    ../target/debug/xingxun-aiops 2>"$work/server.log" &
pid=$!
for attempt in $(seq 1 100); do
    address=$(sed -n 's/^Client API listening on \(127\.0\.0\.1:[0-9]*\)$/\1/p' "$work/server.log")
    if [ -n "$address" ]; then
        if [ "${1:-}" = "--https" ]; then
            node ../tests/with-self-signed-https.mjs "$address" "$work/check" "http://$address" "$work"
        else
            "$work/check" "http://$address" "$work"
        fi
        exit 0
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.2
done
cat "$work/server.log" >&2
exit 1
