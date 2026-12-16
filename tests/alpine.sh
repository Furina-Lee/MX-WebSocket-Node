#!/bin/sh
# Run inside a disposable Alpine container. Stub only the panel authentication.
set -eu
apk add --no-cache openrc
mkdir -p /run/openrc /tmp/bin
touch /run/openrc/softlevel
cat >/tmp/bin/curl <<'EOF'
#!/bin/sh
case "$*" in
  *https://example.invalid/install.sh) cat /src/install.sh ;;
  *https://raw.githubusercontent.com/*/dev/*) for url do :; done; cat "/src/${url##*/}" ;;
  */api/v2/server/machine/nodes) cat >/dev/null; printf '{"nodes":[]}\n200' ;;
  *) exec /usr/bin/curl "$@" ;;
esac
EOF
chmod +x /tmp/bin/curl
export PATH="/tmp/bin:$PATH"
service=mx-websocket-node-ci
trap 'cat /var/log/mx-websocket-node-ci.log 2>/dev/null || true' EXIT
# Exercise the Xboard command under ash with no preinstalled curl, sudo or Bash.
sh -c 'elevate=; if [ "$(id -u)" != 0 ]; then if command -v sudo >/dev/null; then elevate=sudo; elif command -v doas >/dev/null; then elevate=doas; else echo "Please run as root" >&2; exit 1; fi; fi; if [ -f /etc/alpine-release ]; then $elevate apk add --no-cache bash curl ca-certificates || exit 1; fi; installer=$(curl -fsSL --proto =https --proto-redir =https -- "$1") || exit 1; shift; [ -n "$installer" ] || exit 1; $elevate bash -c "$installer" -- "$@"' -- https://example.invalid/install.sh --mode machine --panel https://127.0.0.1:1 --token test --machine-id 1 --instance ci
app=/opt/mx-websocket-node/ci
"$app/.venv/bin/python" -B -m unittest discover -s tests
flock -n /run/lock/mx-websocket-node-install.lock true
rc-service "$service" status
test -L "/etc/runlevels/default/$service"
test "$(stat -c %a /var/lib/$service)" = 700
test "$(stat -c %a /etc/mx-websocket-node/ci.json)" = 640
# Exercise the actual previous-to-current transition before the update fixtures.
read -r installed digest < "$app/.mx-release"
bash upgrade.sh --version mx-node-20261208 --instance ci
bash upgrade.sh --version "$installed" --instance ci
printf '%s  %s\n' "$digest" "$app/proxy-node" | sha256sum -c -
cmp "$app/mx_node.py" mx_node.py
flock -n /run/lock/mx-websocket-node-install.lock true
bash tests/test_updates.sh ci
