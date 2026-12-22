#!/bin/bash
# Run alongside xingxun-lan and this Mac's private node.json.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
cd "$(dirname "$0")"
label=com.xingxun.lan
base=/Library/PrivilegedHelperTools
dest=$base/$label
plist=/Library/LaunchDaemons/$label.plist

# Only the fixed system paths below are referenced at boot. The existing
# client uses SUDO_UID/GID to drop privileges after creating its utun.
make_plist() {
    cat <<XML
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$label</string>
    <key>ProgramArguments</key>
    <array>
        <string>$dest/xingxun-lan</string>
        <string>node</string>
        <string>$dest/node.json</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>SUDO_UID</key><string>$1</string>
        <key>SUDO_GID</key><string>$2</string>
    </dict>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ThrottleInterval</key><integer>10</integer>
    <key>StandardErrorPath</key><string>$dest/node.log</string>
</dict>
</plist>
XML
}

digest() { shasum -a 256 < "$1" | cut -d ' ' -f1; }
fail() { echo "$*" >&2; exit 1; }

if [[ ${1:-} == --system ]]; then
    [[ $EUID == 0 && $# == 5 && $2 =~ ^[1-9][0-9]*$ && $3 =~ ^[1-9][0-9]*$ ]] || exit 2
    for p in "$dest" "$plist"; do
        [[ ! -e $p && ! -L $p ]] || fail "已有 $p，停止以保留原服务。"
    done
    [[ -d $base ]] || mkdir -m 755 "$base"
    [[ ! -L $base && $(stat -f %u "$base") == 0 ]] || fail '安装目录必须由 root 持有。'
    mkdir -m 700 "$dest"
    trap 'unlink "$dest/xingxun-lan" 2>/dev/null || :
          unlink "$dest/node.json" 2>/dev/null || :
          unlink "$dest/launch.plist" 2>/dev/null || :
          rmdir "$dest" 2>/dev/null || :' EXIT
    install -o root -g wheel -m 700 xingxun-lan "$dest/xingxun-lan"
    install -o root -g wheel -m 600 node.json "$dest/node.json"
    [[ $(digest "$dest/xingxun-lan") == "$4" && $(digest "$dest/node.json") == "$5" ]] ||
        fail '授权期间文件发生变化，停止安装。'
    make_plist "$2" "$3" > "$dest/launch.plist"
    plutil -lint "$dest/launch.plist"
    install -o root -g wheel -m 644 "$dest/launch.plist" "$plist"
    trap - EXIT
    unlink "$dest/launch.plist"
    launchctl bootstrap system "$plist"
    echo '已向系统注册星巡组网客户端。'
    exit 0
fi

[[ $(uname -s) == Darwin && $EUID != 0 ]] || fail '请以本机登录用户运行安装程序。'
[[ -x xingxun-lan && -f node.json && ! -L node.json ]] || fail '缺少客户端或本机配对配置。'
[[ $(stat -f %u node.json) == "$EUID" && $(stat -f %Lp node.json) == 600 ]] ||
    fail 'node.json 应由本机用户持有，权限为 600。'
./xingxun-lan panel-key node.json >/dev/null
gid=$(id -g)
make_plist "$EUID" "$gid" | plutil -lint -
if launchctl print "system/$label" >/dev/null 2>&1 || [[ -e $plist ]]; then
    fail '本机已安装组网服务。'
fi
if lsof -nP -iTCP:27967 -sTCP:LISTEN >/dev/null 2>&1; then
    fail '本机控制端口 27967 已占用，请先停止前台节点。'
fi
args=("$PWD/$(basename "$0")" --system "$EUID" "$gid" "$(digest xingxun-lan)" "$(digest node.json)")
case ${1:-} in
    --check) echo '本机配置和启动项检查通过。' ;;
    --terminal) exec sudo /bin/bash "${args[@]}" ;;
    '') /usr/bin/osascript - "${args[@]}" <<'APPLESCRIPT'
on run argv
    set cmd to "/bin/bash"
    repeat with arg in argv
        set cmd to cmd & " " & quoted form of (contents of arg)
    end repeat
    do shell script cmd with administrator privileges with prompt "安装星巡异地组网客户端，创建虚拟网卡并设置开机自启。"
end run
APPLESCRIPT
    ;;
    *) fail '用法  install-mac.command [--check|--terminal]' ;;
esac
