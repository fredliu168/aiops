#!/bin/sh
# Run from mobile_client after cargo build --locked at repository root.
set -eu
temp=$(mktemp -d)
cleanup() {
  if [ -n "${pid:-}" ]; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
  rm -rf "$temp"
}
trap cleanup EXIT
unset PLAYGROUND_DB PLAYGROUND_NODE TEST_HTTPS_URL
mkdir "$temp/data"
openssl rand -hex 32 > "$temp/key"
echo running > "$temp/state"
SMOKE_CONTAINER_ID=$(openssl rand -hex 32)
export SMOKE_CONTAINER_ID
cat > "$temp/docker" <<'STUB'
#!/bin/sh
set -eu
id=$SMOKE_CONTAINER_ID
read -r state < "$PLAYGROUND_DIR/state"
if [ "$*" = 'container ls -a --no-trunc --format {{json .}}' ]; then
  [ "$state" != removed ] || exit 0
  printf '{"ID":"%s","Names":"sample","State":"%s","Image":"example","Status":"%s"}\n' "$id" "$state" "$state"
  exit 0
fi
# Exact arguments reject truncated IDs, names and any extra flags, including -f.
if [ "$#" != 3 ] || [ "$1" != container ] || [ "$3" != "$id" ]; then
  echo "unexpected docker arguments: $*" >&2
  exit 1
fi
case "$2:$state" in
  stop:running) next=exited ;;
  start:exited) next=running ;;
  rm:exited) next=removed ;;
  rm:running) echo 'container is running' >&2; exit 1 ;;
  *) echo "invalid transition: $2:$state" >&2; exit 1 ;;
esac
echo "$next" > "$PLAYGROUND_DIR/state"
echo "$id"
STUB
chmod +x "$temp/docker"
cat > "$temp/agent.mjs" <<'STUB'
process.stdin.once('data', chunk => {
  const request = JSON.parse(String(chunk));
  if (!request.diagnostics) process.exit(1);
  for (const type of ['begin','delta','done']) console.log(JSON.stringify({type,text:'ok'}));
  process.exit(0);
});
STUB
export KEY_FILE="$temp/key" FILE_ROOT="$temp/data" BROWSE_HOME="$temp/data" PLAYGROUND_DIR="$temp"
LISTEN=127.0.0.1:0 SHELL=/bin/sh PATH="$temp:$PATH" ../target/debug/xingxun-aiops 2>"$temp/server.log" &
pid=$!
for attempt in $(seq 1 100); do
  LISTEN=$(sed -n 's/^Client API listening on \(127\.0\.0\.1:[0-9]*\)$/\1/p' "$temp/server.log")
  if [ -n "$LISTEN" ]; then break; fi
  kill -0 "$pid" 2>/dev/null || break
  sleep 0.2
done
if [ -z "$LISTEN" ]; then
  cat "$temp/server.log" >&2
  exit 1
fi
export LISTEN
curl -fsS "http://$LISTEN/health" >/dev/null
kill -0 "$pid"
if [ "${1:-}" = "--https" ]; then
  node ../tests/with-self-signed-https.mjs "$LISTEN" dart --enable-asserts tool/smoke.dart
else
  dart --enable-asserts tool/smoke.dart
fi
