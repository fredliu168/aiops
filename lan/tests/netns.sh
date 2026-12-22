#!/bin/bash
# Linux integration test. Three transient namespaces, no change to host routes.
set -euo pipefail
if [[ ${1:-} != --isolated ]]; then
  exec unshare --net --pid --fork --mount-proc --kill-child bash "$0" --isolated "$@"
fi
[[ $$ == 1 ]] || { echo "Need a fresh PID namespace" >&2; exit 1; }
bin=$(realpath "$2")
work=$(mktemp -d)
cd "$work"
trap 'for pid in $(jobs -pr); do kill "$pid" 2>/dev/null || :; done; unlink pair/a.json; unlink pair/b.json; unlink pair/relay.json; rmdir pair; cd /; rmdir "$work"' EXIT
ip link set lo up
ip link add br0 type bridge
ip addr add 192.0.2.1/24 dev br0
ip link set br0 up
"$bin" init 192.0.2.1:27966 pair
"$bin" relay pair/relay.json &
for side in a b; do
    unshare --net sleep 65 &
    p=$!
    sleep 0.15
    if [[ $side == a ]]; then a=$p; n=2; else b=$p; n=3; fi
    ip link add "v$side" type veth peer name "p$side"
    ip link set "v$side" master br0
    ip link set "v$side" up
    ip link set "p$side" netns "$p"
    nsenter -t "$p" -n ip link set lo up
    nsenter -t "$p" -n ip addr add "192.0.2.$n/24" dev "p$side"
    nsenter -t "$p" -n ip link set "p$side" up
    nsenter -t "$p" -n "$bin" node "pair/$side.json" &
done
panel() {
    nsenter -t "$a" -n python3 - "$@" <<'PY'
import hashlib,hmac,json,socket,sys
cmd=bytes([int(sys.argv[1])])
key=bytes(json.load(open('pair/a.json'))['panel'])
with socket.create_connection(('127.0.0.1',27967),2) as s:
 f=s.makefile('rb')
 nonce=f.read(32)
 s.sendall(cmd+hmac.digest(key,b'XLAN/1 request'+nonce+cmd,'sha256'))
 tag=f.read(32)
 body=f.read()
 assert hmac.compare_digest(tag,hmac.digest(key,b'XLAN/1 response'+nonce+cmd+body,'sha256'))
 data=json.loads(body)
 print(data)
 if len(sys.argv)>2: assert data['path']==sys.argv[2]
PY
}
sleep 6
panel 0 direct
nsenter -t "$a" -n ping -c 2 -W 2 -s 1252 10.231.247.2
nsenter -t "$b" -n python3 - <<'PY' &
import socket
with socket.socket() as s:
 s.settimeout(6)
 s.bind(('10.231.247.2',28137))
 s.listen()
 client,addr=s.accept()
 assert addr[0]=='10.231.247.1'
 with client:
  client.sendall(bytes(range(256))*4096)
PY
tcp=$!
sleep 0.3
nsenter -t "$a" -n python3 - <<'PY'
import socket
with socket.create_connection(('10.231.247.2',28137),5) as s:
 assert s.makefile('rb').read()==bytes(range(256))*4096
 print('TCP 1 MiB OK')
PY
wait "$tcp"
# Drop only the test peer's UDP traffic. The TCP control stream stays up.
nsenter -t "$a" -n ip route add blackhole 192.0.2.3/32
sleep 7
panel 0 relay
nsenter -t "$b" -n ping -c 2 -W 2 10.231.247.1
nsenter -t "$a" -n ip route del blackhole 192.0.2.3/32
sleep 3
panel 0 direct
panel 2 paused
panel 4 paused
panel 1
sleep 5
panel 0 relay
nsenter -t "$a" -n ping -c 2 -W 2 10.231.247.2
