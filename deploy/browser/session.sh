#!/bin/sh
# Host-side helper; only a random internal session ID is accepted.
set -eu
id=$1
case "$id" in *[!0-9a-f]*|'') exit 2;; esac
[ "${#id}" = 64 ]
name=xingxun-browser-$id
dir=/run/xingxun-browser/$id
cleanup() {
    docker rm -f "$name" >/dev/null 2>&1 || true
    rm -f "$dir/ready" "$dir/rfb" "$dir/url"
    rmdir "$dir" 2>/dev/null || true
}
if [ "${2:-}" = stop ]; then cleanup; exit; fi
install -d -m 0700 /run/xingxun-browser
install -d -m 0700 -o 1000 -g 1000 "$dir"
trap cleanup EXIT
docker run -d --rm --name "$name" --network bridge --cap-drop ALL --security-opt no-new-privileges --read-only --memory 1g --cpus 1.5 --pids-limit 320 --shm-size 192m --tmpfs /tmp:rw,nosuid,nodev,size=300m,mode=1777 --sysctl net.ipv6.conf.all.disable_ipv6=1 --mount "type=bind,src=$dir,dst=/session" xingxun-aiops:interactive-browser >/dev/null
pid=$(docker inspect --format '{{.State.Pid}}' "$name")
rule(){ nsenter -t "$pid" -n iptables "$@"; }
rule -P OUTPUT DROP
rule -A OUTPUT -o lo -j ACCEPT
# Resolve only through the host-configured resolver, and allow web traffic only to public IPv4.
for dns in $(docker exec "$name" awk '/^nameserver /{print $2}' /etc/resolv.conf); do
    case "$dns" in *[!0-9.]*|'') continue;; esac
    rule -A OUTPUT -d "$dns" -p udp --dport 53 -j ACCEPT
    rule -A OUTPUT -d "$dns" -p tcp --dport 53 -j ACCEPT
done
for net in 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 192.0.2.0/24 192.88.99.0/24 192.168.0.0/16 198.18.0.0/15 198.51.100.0/24 203.0.113.0/24 224.0.0.0/4 240.0.0.0/4 $(ip -4 -o addr show | awk '{split($4,a,"/");print a[1]}'); do
    rule -A OUTPUT -d "$net" -j REJECT
done
rule -A OUTPUT -p tcp -m multiport --dports 80,443 -j ACCEPT
umask 077
cat > "$dir/url"
chown 1000:1000 "$dir/url"
touch "$dir/ready"
trap - EXIT
