#!/bin/sh
# Run inside a disposable Alpine container. Stub only the panel authentication.
set -eu
apk add --no-cache openrc bash curl ca-certificates
mkdir -p /run/openrc /tmp/bin
touch /run/openrc/softlevel
cat >/tmp/bin/curl <<'EOF'
#!/bin/sh
case "$*" in
  */api/v2/server/machine/nodes) cat >/dev/null; printf '{"nodes":[]}\n200' ;;
  *) exec /usr/bin/curl "$@" ;;
esac
EOF
chmod +x /tmp/bin/curl
export PATH="/tmp/bin:$PATH"
service=mx-websocket-node-ci
trap 'ps -ef; ls -la /var/log; cat /var/log/mx-websocket-node-ci.log 2>/dev/null || true' EXIT
bash install.sh --mode machine --panel https://127.0.0.1:1 --token test --machine-id 1 --instance ci
app=/opt/mx-websocket-node/ci
"$app/.venv/bin/python" -B -m unittest discover -s tests
flock -n /run/lock/mx-websocket-node-install.lock true
rc-service "$service" status
test -L "/etc/runlevels/default/$service"
test "$(stat -c %a /var/lib/$service)" = 700
test "$(stat -c %a /etc/mx-websocket-node/ci.json)" = 640
ps -ef
bash upgrade.sh --version mx-node-20261208 --instance ci
flock -n /run/lock/mx-websocket-node-install.lock true
rc-service "$service" stop
