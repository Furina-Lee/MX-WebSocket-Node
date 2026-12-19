#!/usr/bin/env bash
# Run only in an ephemeral Debian 11 container. No real panel or service manager.
set -euo pipefail
[[ ${MX_DISPOSABLE_TEST:-} == 1 && -e /.dockerenv ]]
grep -qx 'VERSION_CODENAME=bullseye' /etc/os-release
python3 -c 'import sys; assert sys.version_info[:2] == (3,9)'
mkdir -p /run/lock /etc/systemd/system
fixture=$(mktemp -d)
export fixture
cat > "$fixture/systemctl" <<'STUB'
#!/bin/bash
case "$1" in
  show) echo not-found ;;
  is-active) exit 3 ;;
  daemon-reload|enable) echo "$*" >>"$fixture/service.log" ;;
  *) exit 2 ;;
esac
STUB
cat > "$fixture/apt-get" <<'STUB'
#!/bin/bash
touch "$fixture/apt-called"
exit 100
STUB
cat > "$fixture/curl" <<'STUB'
#!/bin/bash
set -eu
case "${!#}" in
  */api/v2/server/machine/nodes) cat >/dev/null; printf '{"nodes":[]}\n200' ;;
  https://raw.githubusercontent.com/Furina-Lee/MX-WebSocket-Node/dev/*)
    file=${!#}; cat "/src/${file##*/}" ;;
  https://github.com/astral-sh/python-build-standalone/releases/download/*)
    if [[ ${MX_BAD_ARCHIVE:-} == 1 ]]; then
      while [[ $1 != -o ]]; do shift; done
      printf 'not a Python archive' >"$2"
    else
      exec /usr/bin/curl "$@"
    fi ;;
  *) exit 2 ;;
esac
STUB
chmod +x "$fixture"/{systemctl,apt-get,curl}
export PATH="$fixture:$PATH" PYTHONDONTWRITEBYTECODE=1 PIP_DISABLE_PIP_VERSION_CHECK=1
args=(--mode machine --panel https://127.0.0.1:1 --token test --machine-id 1 --binary /bin/true)
# Match Xboard's bash -c bootstrap. Failed downloads must not reserve the instance.
if MX_BAD_ARCHIVE=1 bash -c "$(cat install.sh)" -- "${args[@]}" >"$fixture/bad.log" 2>&1; then
  echo 'Accepted corrupt Python download' >&2
  exit 1
fi
grep -F '独立 Python SHA-256 校验失败' "$fixture/bad.log" || { cat "$fixture/bad.log"; exit 1; }
[[ ! -f /etc/mx-websocket-node/config.json && ! -f /etc/systemd/system/mx-websocket-node.service ]]
app=/opt/mx-websocket-node
python3 -m venv --without-pip "$app/.venv"
bash -c "$(cat install.sh)" -- "${args[@]}"
[[ ! -e $fixture/apt-called ]]
test -f "$app"/.previous-venv.*/venv/pyvenv.cfg
grep -Fx 'enable --now mx-websocket-node.service' "$fixture/service.log"
python3 -c 'import sys; assert sys.version_info[:2] == (3,9)'
# Exercise the same user and import paths as the unit, and a future dependency upgrade.
(
  cd "$app"
  runuser -u mxnode -- .venv/bin/python -B -c '
import sys, ssl, sqlite3, aiohttp, mx_node, machine
assert sys.version_info[:2] >= (3,10)
assert sys.base_prefix.startswith("/opt/mx-websocket-node/.python-")
assert ssl.create_default_context().get_ca_certs()
print("MX runtime:", sys.version.split()[0], "aiohttp:", aiohttp.__version__)'
)
"$app/.venv/bin/python" -m venv "$fixture/replacement"
"$fixture/replacement/bin/python" -m pip --version
"$app/.venv/bin/python" -B -m unittest discover -s tests
