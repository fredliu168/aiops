#!/bin/sh
# Run as the host account whose permissions the terminal should use.
set -eu
target=${1:?Usage: enable-host-terminal.sh host-address}
account=$(id -un)
case "$account" in *[!a-zA-Z0-9_.-]*) echo 'Unsupported account name' >&2; exit 1;; esac
case "$target" in *[!a-zA-Z0-9.:-]*) echo 'Invalid host address' >&2; exit 1;; esac
base="$HOME/.config/xingxun"
mkdir -p "$base" "$HOME/.ssh"
chmod 700 "$base" "$HOME/.ssh"
if [ ! -f "$base/terminal_ed25519" ]; then
  ssh-keygen -q -t ed25519 -N '' -f "$base/terminal_ed25519" -C xingxun-host-terminal
fi
public=$(cat "$base/terminal_ed25519.pub")
touch "$HOME/.ssh/authorized_keys"
if ! grep -Fq "$public" "$HOME/.ssh/authorized_keys"; then
  printf 'no-agent-forwarding,no-port-forwarding,no-X11-forwarding %s\n' "$public" >> "$HOME/.ssh/authorized_keys"
fi
chmod 600 "$HOME/.ssh/authorized_keys"
printf '%s %s\n' "$target" "$(cat /etc/ssh/ssh_host_ed25519_key.pub)" > "$base/terminal_known_hosts"
cat > "$base/terminal-shell" <<EOF
#!/bin/sh
exec /usr/bin/ssh -tt -o BatchMode=yes -o StrictHostKeyChecking=yes -o IdentitiesOnly=yes -o ClearAllForwardings=yes -o ConnectTimeout=10 -o ServerAliveInterval=30 -o UserKnownHostsFile='$base/terminal_known_hosts' -i '$base/terminal_ed25519' '$account@$target'
EOF
chmod 700 "$base/terminal-shell"
echo "Host terminal configured for $account@$target"
