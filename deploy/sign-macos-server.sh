#!/bin/sh
# Give macOS server builds a stable code identity for TCC.
#
# An ordinary ad-hoc signature pins its designated requirement to the cdhash,
# which changes after every rebuild. macOS then treats each build as a new app
# and Screen Recording / Accessibility grants stop matching. Pin an identifier
# based requirement instead so the server's TCC grants survive later builds.
set -eu
binary=${1:-target/release/xingxun-aiops}
identifier=com.xingxun.server
if [ ! -f "$binary" ]; then
  echo "找不到服务端二进制：$binary" >&2
  exit 1
fi
/usr/bin/codesign --force --sign - --identifier "$identifier" \
  --requirements "=designated => identifier \"$identifier\"" "$binary"
/usr/bin/codesign --verify --strict "$binary"
echo "已签名 $binary"
/usr/bin/codesign -d -r- "$binary" 2>&1 | sed -n 's/^designated => /designated requirement: /p'
