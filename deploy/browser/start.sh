#!/bin/sh
set -eu
# Wait for host-side network rules before launching any client.
while [ ! -f /session/ready ]; do sleep .2; done
mkdir -p "$HOME"
Xvfb "$DISPLAY" -screen 0 1280x800x24 -nolisten tcp -ac &
sleep 0.5
openbox >/tmp/wm.log 2>&1 &
mkdir -p "$HOME/firefox"
printf '%s\n' 'user_pref("signon.rememberSignons", false);' 'user_pref("browser.shell.checkDefaultBrowser", false);' 'user_pref("browser.aboutwelcome.enabled", false);' > "$HOME/firefox/user.js"
timeout 3600 firefox-esr --no-remote --profile "$HOME/firefox" --width 1280 --height 800 "$(cat /session/url)" >/tmp/browser.log 2>&1 &
browser=$!
x11vnc -display "$DISPLAY" -localhost -rfbport 5900 -nopw -forever -quiet >/tmp/vnc.log 2>&1 &
until socat -T1 -u TCP:127.0.0.1:5900 OPEN:/dev/null 2>/dev/null; do sleep .2; done
socat UNIX-LISTEN:/session/rfb,fork,mode=0600 TCP:127.0.0.1:5900 &
wait "$browser"
