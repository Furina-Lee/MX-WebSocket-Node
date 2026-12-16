#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077

fail() { printf '%s\n' "$*" >&2; exit 1; }
instance=
version=
action=manual
while (( $# )); do
    case "$1" in
        --enable-auto|--disable-auto|--status|--check|--auto|--watch)
            [[ $action == manual ]] || fail '只能指定一种更新操作。'
            action=$1; shift ;;
        --instance|--version)
            (( $# >= 2 )) && [[ -n $2 ]] || fail "缺少 $1 的参数。"
            if [[ $1 == --instance ]]; then instance=$2; else version=$2; fi
            shift 2 ;;
        -h|--help)
            printf '%s\n' '用法：sudo bash upgrade.sh [--instance NAME] [--check | --status | --enable-auto | --disable-auto | --version TAG]'
            exit 0 ;;
        *) fail "未知参数：$1" ;;
    esac
done

[[ $EUID == 0 && $(uname -s) == Linux ]] || fail '请在 Linux 节点机上以 root 执行。'
[[ -z $instance || $instance =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]] || fail '实例名称无效。'
[[ -z $version || $version =~ ^mx-node-[0-9]{8}([.-][0-9]+)?$ ]] || fail '无效的 MX 节点发行标签。'
[[ -z $version || $action == manual ]] || fail '--version 只能用于手动安装特定版本。'
alpine=0
manager=systemctl
if [[ -f /etc/alpine-release ]]; then
    alpine=1
    manager=rc-service
    mkdir -p /run/lock /var/backups
fi
for command in curl python3 "$manager" flock sha256sum; do
    command -v "$command" >/dev/null || fail "缺少命令：$command"
done

app=/opt/mx-websocket-node
config=/etc/mx-websocket-node/config.json
service=mx-websocket-node.service
if [[ -n $instance ]]; then
    app="$app/$instance"
    config="/etc/mx-websocket-node/$instance.json"
    service="mx-websocket-node@$instance.service"
fi
if (( alpine )); then service="mx-websocket-node${instance:+-$instance}"; fi
unit="mx-node-update${instance:+-$instance}"
updater="$app/upgrade.sh"
marker="$app/.mx-release"
args=()
if [[ -n $instance ]]; then args=(--instance "$instance"); fi

# OpenRC uses a dedicated supervisor, without changing the host's crontab.
if [[ $action == --watch ]]; then
    (( alpine )) || fail '此模式仅供 OpenRC 使用。'
    trap 'kill "$sleeper" 2>/dev/null || true; exit 0' TERM INT
    delay=$((300 + RANDOM % 901))
    while true; do
        sleep "$delay" &
        sleeper=$!
        wait "$sleeper"
        bash "$updater" --auto "${args[@]}" || echo "自动更新失败：$service" >&2
        delay=21600
    done
fi

scheduled() {
    if (( alpine )); then
        [[ -L /etc/runlevels/default/$unit ]] && rc-service "$unit" status >/dev/null 2>&1
    else
        systemctl is-enabled --quiet "$unit.timer" && systemctl is-active --quiet "$unit.timer"
    fi
}

enable_auto() (
    local dir source
    dir=$(mktemp -d)
    trap 'rm -rf -- "$dir"' EXIT
    source=${BASH_SOURCE[0]:-}
    if [[ -n $source && -f $source ]]; then
        cp -- "$source" "$dir/updater"
    elif [[ ${BASH_EXECUTION_STRING:-} == '#!/usr/bin/env bash'* ]]; then
        printf '%s\n' "$BASH_EXECUTION_STRING" > "$dir/updater"
    else
        fail '请先下载 upgrade.sh，再使用 bash upgrade.sh --enable-auto。'
    fi
    bash -n "$dir/updater"
    install -m 0700 "$dir/updater" "$updater.new"
    mv -f -- "$updater.new" "$updater"
    if (( alpine )); then
        cat > "$dir/openrc" <<EOF
#!/sbin/openrc-run
description="MX release checks for $service"
supervisor=supervise-daemon
command="/bin/bash"
command_args="$updater --watch ${args[*]}"
respawn_delay=30
output_log="/var/log/$unit.log"
error_log="/var/log/$unit.log"
depend() {
    need net
}
EOF
        install -m 0755 "$dir/openrc" "/etc/init.d/$unit"
        rc-update add "$unit" default
        if rc-service "$unit" status >/dev/null 2>&1; then
            rc-service "$unit" restart 9>&-
        else
            rc-service "$unit" start 9>&-
        fi
        rc-service "$unit" status
    else
        cat > "$dir/service" <<EOF
[Unit]
Description=Update MX stable release for $service
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash $updater --auto ${args[*]}
TimeoutStartSec=30min
UMask=0077
EOF
        cat > "$dir/timer" <<EOF
[Unit]
Description=Check MX stable releases for $service

[Timer]
OnActiveSec=5min
RandomizedDelaySec=15min
OnUnitInactiveSec=6h

[Install]
WantedBy=timers.target
EOF
        install -m 0644 "$dir/service" "/etc/systemd/system/$unit.service"
        install -m 0644 "$dir/timer" "/etc/systemd/system/$unit.timer"
        systemctl daemon-reload
        systemctl enable --now "$unit.timer"
    fi
    echo "$service 自动更新已启用（$unit，每 6 小时检查正式版）。"
    trap - EXIT
    rm -rf -- "$dir"
)

disable_auto() {
    if (( alpine )); then
        if [[ -x /etc/init.d/$unit ]]; then
            if rc-service "$unit" status >/dev/null 2>&1; then rc-service "$unit" stop; fi
            if [[ -L /etc/runlevels/default/$unit ]]; then rc-update del "$unit" default; fi
            rm -f -- "/etc/init.d/$unit"
        fi
    elif [[ -f /etc/systemd/system/$unit.timer ]]; then
        systemctl disable --now "$unit.timer"
        rm -f -- "/etc/systemd/system/$unit.timer" "/etc/systemd/system/$unit.service"
        systemctl daemon-reload
    fi
    echo "$service 自动更新已关闭。"
}

mkdir -p /run/lock
exec 9>/run/lock/mx-websocket-node-install.lock
flock -w 180 9 || fail '另一项节点安装或升级正在运行。'
if [[ $action == --disable-auto ]]; then disable_auto; exit 0; fi
[[ -f $config && -x $app/.venv/bin/python ]] || fail "未找到 $service 的配置或 Python 环境。"
if (( alpine )); then
    [[ -x /etc/init.d/$service ]] || fail "未找到 OpenRC 服务 $service。"
else
    [[ $(systemctl show -p LoadState --value "$service") == loaded ]] || fail "未找到 systemd 单元 $service。"
fi
case "$(uname -m)" in
    x86_64) arch=amd64 ;;
    aarch64) arch=arm64 ;;
    *) fail '仅支持 Linux amd64 和 arm64。' ;;
esac

manage() {
    if (( alpine )); then rc-service "$service" "$1" 9>&-; else systemctl "$1" "$service"; fi
}

active() {
    if (( alpine )); then manage status >/dev/null; else systemctl is-active --quiet "$service"; fi
}

main_pid() {
    if (( ! alpine )); then systemctl show -p MainPID --value "$service"; return; fi
    # Check the worker itself, since supervise-daemon survives worker crashes.
    python3 - "$app" "$config" <<'PY'
import os, pathlib, sys
args = [os.fsencode(sys.argv[1] + '/mx_node.py'), os.fsencode(sys.argv[2])]
for path in pathlib.Path("/proc").glob("[0-9]*/cmdline"):
    try:
        if path.read_bytes().split(b"\0")[1:3] == args:
            print(path.parent.name)
    except OSError:
        pass
PY
}

download() {
    curl -fsSL --proto '=https' --proto-redir '=https' --retry 2 --connect-timeout 10 --max-time 90 -- "$1"
}

repo=Furina-Lee/MX-WebSocket-Node
kernel="mx-proxy-node-linux-$arch"
local_hash=$(sha256sum "$app/proxy-node")
local_hash=${local_hash%% *}
current=
if [[ -s $marker ]]; then
    read -r name digest < "$marker"
    if [[ $name =~ ^mx-node-[0-9]{8}([.-][0-9]+)?$ && $digest == "$local_hash" ]]; then
        current=$name
    fi
fi

save_release() {
    printf '%s %s\n' "$1" "$2" > "$marker.new"
    mv -f -- "$marker.new" "$marker"
}

if [[ $action == --status ]]; then
    echo "$service 当前版本：${current:-未登记}"
    if scheduled; then echo "自动更新已开启：$unit"; else echo '自动更新未开启或未运行。'; fi
    exit 0
fi
if [[ $action == --enable-auto && -n $current ]]; then
    enable_auto
    exit 0
fi
if [[ $action == --auto ]]; then
    scheduled && active || { echo "$service 或更新任务已停止，跳过。"; exit 0; }
fi

expected=
if [[ -z $version ]]; then
    # Old installations have no marker. Identify an official kernel by its
    # release asset digest, never by a file timestamp or the latest tag alone.
    plan=$(download "https://api.github.com/repos/$repo/releases?per_page=100" | python3 -c '
import json, re, sys
kernel, installed, current = sys.argv[1:]
def rank(tag):
    m = re.fullmatch(r"mx-node-([0-9]{8})(?:[.-]([0-9]+))?", tag)
    return (int(m[1]), int(m[2] or 0)) if m else None
releases = []
for r in json.load(sys.stdin):
    tag = r["tag_name"]
    if r["draft"] or r["prerelease"] or not rank(tag):
        continue
    assets = {a["name"]: a.get("digest") for a in r["assets"] if a["state"] == "uploaded"}
    digest = assets.get(kernel) or ""
    if "SHA256SUMS" not in assets or not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
        continue
    releases.append((rank(tag), tag, digest[7:]))
if not releases:
    sys.exit("未找到带有校验信息的正式发行版。")
latest, tag, expected = max(releases)
if not current:
    matches = [r for r in releases if r[2] == installed]
    if not matches:
        sys.exit("无法识别本机内核，已保留原文件。请先用 --version 明确选择要安装的正式版。")
    current = min(matches)[1]
print(current, tag, expected, int(latest > rank(current)))
' "$kernel" "$local_hash" "$current") || fail '无法确认 MX 版本，本次没有升级。'
    read -r current version expected newer <<< "$plan"
    echo "$service 当前版本：$current，最新正式版：$version。"
    if [[ $action == --check ]]; then
        if (( newer )); then echo '有可用更新。'; else echo '无需更新。'; fi
        exit 0
    fi
    if [[ ! -s $marker || $action == --enable-auto ]]; then save_release "$current" "$local_hash"; fi
    if [[ $action == --enable-auto ]]; then
        enable_auto
        exit 0
    fi
    (( newer )) || { echo '无需更新。'; exit 0; }
    if [[ $action == --auto && -s $app/.mx-failed && $(<"$app/.mx-failed") == "$version" ]]; then
        echo "$version 上次启动失败，自动更新将等待下一版。可手动重试。" >&2
        exit 0
    fi
fi

raw="https://raw.githubusercontent.com/$repo/$version"
assets="https://github.com/$repo/releases/download/$version"
files=(mx_node.py machine.py requirements.txt proxy-node)
backup=
stage=
new_env=
switching=0
was_active=0

cleanup() {
    local status=$?
    trap - EXIT
    set +e
    if (( status != 0 && switching )); then
        printf '%s\n' "$version" > "$app/.mx-failed"
        echo "升级失败，正在恢复 $service。备份在 $backup。" >&2
        local failed=0 file
        for file in "${files[@]}"; do
            cp -p -- "$backup/$file" "$stage/$file.previous" &&
                mv -f -- "$stage/$file.previous" "$app/$file" || failed=1
        done
        if [[ -e $backup/.venv || -L $backup/.venv ]]; then
            if [[ -L $app/.venv ]]; then unlink "$app/.venv" || failed=1; fi
            mv -- "$backup/.venv" "$app/.venv" || failed=1
        fi
        if (( was_active )); then
            manage restart && active || failed=1
        else
            manage stop || failed=1
        fi
        (( failed == 0 )) || echo "自动恢复未完成，请检查备份目录 $backup。" >&2
    fi
    [[ -z $stage ]] || rm -rf -- "$stage"
    if [[ -n $new_env && ! $app/.venv -ef $new_env ]]; then rm -rf -- "$new_env"; fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

stage=$(mktemp -d "$app/.upgrade.XXXXXXXX")
echo "正在升级 $service 到 $version（linux-$arch）。"
for file in "${files[@]}"; do
    if [[ $file == proxy-node ]]; then
        download "$assets/$kernel" > "$stage/$file"
    else
        download "$raw/$file" > "$stage/$file"
    fi
done
download "$assets/SHA256SUMS" > "$stage/SHA256SUMS"
(
    cd "$stage"
    awk -v name="$kernel" '$2 == name {print $1 "  proxy-node"; count++} END {if (count != 1) exit 1}' SHA256SUMS | sha256sum -c -
    if [[ -n $expected ]]; then
        printf '%s  proxy-node\n' "$expected" | sha256sum -c -
    fi
    # SHA256SUMS covers the kernel only. Before using the release's pip input
    # or Python files, also verify them against the Git tree for this tag.
    if [[ -n $expected ]]; then
        download "https://api.github.com/repos/$repo/git/trees/$version" > tree.json
        python3 - <<'PY'
import hashlib, json, pathlib
with open("tree.json", encoding="utf8") as f:
    tree = json.load(f)
blobs = {b["path"]: b["sha"] for b in tree["tree"] if b["type"] == "blob"}
for name in ("mx_node.py", "machine.py", "requirements.txt"):
    data = pathlib.Path(name).read_bytes()
    blob = f"blob {len(data)}\0".encode() + data
    if not data or blobs.get(name) != hashlib.sha1(blob).hexdigest():
        raise SystemExit(f"发行标签文件校验失败：{name}")
PY
    fi
    "$app/.venv/bin/python" -m py_compile mx_node.py machine.py
)
chmod 0644 -- "$stage/mx_node.py" "$stage/machine.py" "$stage/requirements.txt"
chmod 0755 -- "$stage/proxy-node"
new_hash=$(sha256sum "$stage/proxy-node")
new_hash=${new_hash%% *}
if ! cmp -s "$app/requirements.txt" "$stage/requirements.txt"; then
    new_env=$(mktemp -d "$app/.venv-release.XXXXXXXX")
    chmod 0755 "$new_env"
    (
        umask 022
        if (( alpine )); then
            python3 -m venv --without-pip "$new_env"
            python3 -m pip --python "$new_env" install -r "$stage/requirements.txt"
        else
            "$app/.venv/bin/python" -m venv "$new_env"
            "$new_env/bin/python" -m pip install -r "$stage/requirements.txt"
        fi
    )
fi

active && was_active=1
if [[ $action == --auto && $was_active == 0 ]]; then
    echo "$service 已停止，取消本次更新。"
    exit 0
fi
mkdir -p /var/backups
backup=$(mktemp -d /var/backups/mx-node-update.XXXXXXXX)
for file in "${files[@]}"; do
    cp -p -- "$app/$file" "$backup/$file"
done
if [[ -f $marker ]]; then cp -p -- "$marker" "$backup/.mx-release"; fi
switching=1
if [[ -n $new_env ]]; then
    mv -- "$app/.venv" "$backup/.venv"
    ln -s -- "$new_env" "$app/.venv"
fi
for file in "${files[@]}"; do
    mv -f -- "$stage/$file" "$app/$file"
done
manage restart
if (( alpine )); then sleep 1; fi
pid=$(main_pid)
sleep 5
[[ $pid =~ ^[1-9][0-9]*$ && $pid == "$(main_pid)" ]] &&
    active || fail "$service 未能稳定启动。"
save_release "$version" "$new_hash"
switching=0
rm -f -- "$app/.mx-failed"
printf '已更新 %s 到 %s。备份目录：%s\n' "$service" "$version" "$backup"
