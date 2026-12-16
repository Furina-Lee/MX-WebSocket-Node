#!/usr/bin/env bash
# Disposable runners only. Deliver release fixtures over a local curl stub.
set -euo pipefail
instance=${1:-}
args=()
app=/opt/mx-websocket-node
unit=mx-node-update${instance:+-$instance}
service=mx-websocket-node.service
if [[ -n $instance ]]; then
    args=(--instance "$instance")
    app="$app/$instance"
    service="mx-websocket-node@$instance.service"
fi
if [[ -f /etc/alpine-release ]]; then
    service=mx-websocket-node${instance:+-$instance}
    rc-service "$unit" status
    test -L "/etc/runlevels/default/$unit"
    pid() {
        python3 - "$app" <<'PY'
import pathlib, sys
target = (sys.argv[1] + "/mx_node.py").encode()
for p in pathlib.Path("/proc").glob("[0-9]*/cmdline"):
    try:
        if p.read_bytes().split(b"\0")[1:2] == [target]:
            print(p.parent.name)
    except OSError:
        pass
PY
    }
    stop() { rc-service "$service" stop; }
else
    systemctl is-active "$unit.timer"
    systemctl is-enabled "$unit.timer"
    systemd-analyze verify "$unit.timer" "$unit.service"
    pid() { systemctl show -p MainPID --value "$service"; }
    stop() { systemctl stop "$service"; }
fi
flock -n /run/lock/mx-websocket-node-install.lock true
test -x "$app/upgrade.sh"
run() { bash "$app/upgrade.sh" "${args[@]}" "$@"; }
export fixture
fixture=$(mktemp -d)
export PATH="$fixture:$PATH"
cp mx_node.py machine.py requirements.txt "$fixture/"
cp "$app/proxy-node" "$fixture/kernel"
sha256sum "$fixture/kernel" | cut -d' ' -f1 > "$fixture/digest"
cat > "$fixture/curl" <<'EOF'
#!/bin/sh
set -eu
for url do :; done
echo "$url" >> "$fixture/requests"
case "$url" in
    */releases\?per_page=100) cat "$fixture/releases" ;;
    */git/trees/*)
        python3 - "$fixture" <<'PY'
import hashlib, json, pathlib, sys
entries = []
for name in ("mx_node.py", "machine.py", "requirements.txt"):
    data = (pathlib.Path(sys.argv[1]) / name).read_bytes()
    if name == "mx_node.py" and (pathlib.Path(sys.argv[1]) / "fail").exists():
        data = b"raise SystemExit(2)\n"
    digest = hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest()
    entries.append(dict(path=name, type="blob", sha=digest))
print(json.dumps({"tree": entries}))
PY
        ;;
    */SHA256SUMS) echo "$(cat "$fixture/digest")  mx-proxy-node-linux-amd64" ;;
    */mx-proxy-node-linux-amd64) cat "$fixture/kernel" ;;
    */machine.py|*/requirements.txt) cat "$fixture/${url##*/}"
        if test -e "$fixture/wrong_source"; then echo '# unexpected change'; fi ;;
    */mx_node.py)
        if test -e "$fixture/fail"; then echo 'raise SystemExit(2)'; else cat "$fixture/mx_node.py"; fi ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$fixture/curl"
releases() {
    python3 - "$fixture" "$@" <<'PY'
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
digest = "sha256:" + (path / "digest").read_text().strip()
assets = [{"name":"mx-proxy-node-linux-amd64", "digest":digest, "state":"uploaded"},
          {"name":"SHA256SUMS", "state":"uploaded"}]
rows = [{"tag_name": "mx-node-" + v, "draft":False, "prerelease":False, "assets":assets}
        for v in sys.argv[2:]]
rows += [dict(rows[0], tag_name="mx-node-20991231", prerelease=True),
         dict(rows[0], tag_name="mx-node-20991230", draft=True),
         dict(rows[0], tag_name="mx-node-20991229", assets=[]),
         dict(rows[0], tag_name="v2.0.0")]
(path/"releases").write_text(json.dumps(rows))
PY
}
initial=$(cut -d' ' -f1 "$app/.mx-release")
date=${initial#mx-node-}
before=$(pid)
test -n "$before" && test "$before" != 0
run --status
releases "$date"
if [[ -f /etc/alpine-release ]]; then
    python3 - "$app" <<'PY'
import pathlib, sys
for p in pathlib.Path("/proc").glob("[0-9]*/cmdline"):
    try:
        if p.read_bytes().split(b"\0")[1:3] == [(sys.argv[1] + "/upgrade.sh").encode(), b"--watch"]:
            break
    except OSError:
        pass
else:
    sys.exit("OpenRC scheduler is not running")
PY
    run --auto
else
    # Exercise the actual timer's service against the same local release fixture.
    mkdir -p "/run/systemd/system/$unit.service.d"
    printf '[Service]\nEnvironment="PATH=%s" "fixture=%s"\n' "$PATH" "$fixture" > "/run/systemd/system/$unit.service.d/test.conf"
    systemctl daemon-reload
    systemctl start "$unit.service"
fi
test "$(pid)" = "$before"
test "$(wc -l < "$fixture/requests")" -eq 1

# A pre-marker install can opt in via bash -c, without restarting the node.
run --disable-auto
mv "$app/.mx-release" "$fixture/original"
bash -c "$(cat upgrade.sh)" -- --enable-auto "${args[@]}"
cmp "$fixture/original" "$app/.mx-release"
test "$(pid)" = "$before"
releases "$date.9" "$date.10" "$date"
run --check | grep -F "$initial.10"
test "$(pid)" = "$before"
printf 'bad' >> "$fixture/kernel"
if run --auto; then exit 1; fi
cmp "$fixture/original" "$app/.mx-release"
test "$(pid)" = "$before"
cp "$app/proxy-node" "$fixture/kernel"
touch "$fixture/wrong_source"
if run --auto; then exit 1; fi
cmp "$fixture/original" "$app/.mx-release"
test "$(pid)" = "$before"
mv "$fixture/wrong_source" "$fixture/rejected"
run --auto
test "$(cut -d' ' -f1 "$app/.mx-release")" = "$initial.10"
after=$(pid)
test "$after" != "$before"
releases "$date.9"
run --auto
test "$(pid)" = "$after"
if [[ ! -f /etc/alpine-release ]]; then
    # A failed worker must roll back. Do not restart-loop on the same bad release.
    releases "$date.11"
    touch "$fixture/fail"
    if run --auto; then exit 1; fi
    systemctl is-active "$service"
    test "$(cut -d' ' -f1 "$app/.mx-release")" = "$initial.10"
    cmp "$app/mx_node.py" mx_node.py
    restored=$(pid)
    run --auto
    test "$restored" = "$(pid)"
fi
stop
n=$(wc -l < "$fixture/requests")
run --auto
test "$(wc -l < "$fixture/requests")" -eq "$n"
run --disable-auto
run --disable-auto
if [[ -f /etc/alpine-release ]]; then
    test ! -e "/etc/init.d/$unit"
else
    test ! -e "/etc/systemd/system/$unit.timer"
fi
echo 'MX automatic update checks passed'
