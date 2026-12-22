#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
echo "在星巡的「系统设置 → 异地组网」中输入下方本机控制码。请勿转发控制码。"
./xingxun-lan panel-key node.json
echo "需要本机管理员权限创建虚拟网卡。保持此窗口打开，按 Control+C 停止。"
exec /usr/bin/sudo ./xingxun-lan node node.json
