#!/usr/bin/env bash
# Run on an ephemeral Ubuntu runner.
set -euo pipefail
bin=$(mktemp -d)
cat > "$bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  */api/v2/server/machine/nodes) cat >/dev/null; printf '{"nodes":[]}\n200' ;;
  *) exec /usr/bin/curl "$@" ;;
esac
EOF
chmod +x "$bin/curl"
export PATH="$bin:/usr/sbin:/usr/bin:/sbin:/bin"
trap 'journalctl --no-pager -n 30 -u mx-websocket-node.service -u mx-node-update.service' EXIT
bash install.sh --mode machine --panel https://127.0.0.1:1 --token test --machine-id 1
bash tests/test_updates.sh
