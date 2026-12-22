#!/bin/bash
# Stage a pair in new private directories. Never send either peer key to
# the coordinator, accept arbitrary SSH options, or replace existing keys.
set -euo pipefail
umask 077
cd "$(dirname "$0")"
if [[ $# != 3 || ! $1 =~ ^[a-zA-Z0-9_][a-zA-Z0-9_-]*@([0-9]+[.]){3}[0-9]+$ ||
      ! $2 =~ ^[a-zA-Z0-9_][a-zA-Z0-9_-]*@[a-zA-Z0-9_.-]+$ || ! $3 =~ ^[1-9][0-9]{0,4}$ ]]; then
    echo '用法  bash prepare-macs.sh ubuntu@公网IPv4 用户@远端Mac SSH端口' >&2
    exit 2
fi
server=$1
mac=$2
port=$3
home="$HOME/.xingxun-lan"
[[ -x ./xingxun-lan && -x ./xingxun-lan-linux && -x ./start-mac.command ]] ||
    { echo '请在已构建的组网工具包内运行。' >&2; exit 1; }
[[ ! -e $home ]] || { echo "$home 已存在，停止以保留原配置。" >&2; exit 1; }
ssh -o StrictHostKeyChecking=yes "$server" 'test "$(uname -sm)" = "Linux x86_64" && test ! -e "$HOME/.xingxun-lan"'
ssh -o StrictHostKeyChecking=yes -p "$port" "$mac" 'test "$(uname -sm)" = "Darwin arm64" && test ! -e "$HOME/.xingxun-lan"'
mkdir -m 700 "$home"
./xingxun-lan init "${server#*@}:27966" "$home/pair"
# Leave files in the private staging directory on partial failure for
# recovery. Only unlink staging copies after both verified transfers.
install -m 700 xingxun-lan start-mac.command "$home/"
install -m 600 "$home/pair/a.json" "$home/node.json"
ssh -o StrictHostKeyChecking=yes "$server" 'umask 077; mkdir -m 700 "$HOME/.xingxun-lan"'
scp -o StrictHostKeyChecking=yes ./xingxun-lan-linux "$home/pair/relay.json" "$server:.xingxun-lan/"
ssh -o StrictHostKeyChecking=yes "$server" 'cd "$HOME/.xingxun-lan" && chmod 600 relay.json && chmod 700 xingxun-lan-linux'
ssh -o StrictHostKeyChecking=yes -p "$port" "$mac" 'umask 077; mkdir -m 700 "$HOME/.xingxun-lan"'
scp -o StrictHostKeyChecking=yes -P "$port" ./xingxun-lan ./start-mac.command "$mac:.xingxun-lan/"
scp -o StrictHostKeyChecking=yes -P "$port" "$home/pair/b.json" "$mac:.xingxun-lan/node.json"
ssh -o StrictHostKeyChecking=yes -p "$port" "$mac" 'cd "$HOME/.xingxun-lan" && chmod 600 node.json && chmod 700 xingxun-lan start-mac.command'
for name in a.json b.json relay.json; do unlink "$home/pair/$name"; done
rmdir "$home/pair"
echo "组网文件准备完毕，尚未启动任何服务。"
echo "启动中转  ssh -t $server 'cd ~/.xingxun-lan && ./xingxun-lan-linux relay relay.json'"
echo '两台 Mac 分别在终端执行  ~/.xingxun-lan/start-mac.command'
