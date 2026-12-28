import asyncio
import contextlib
import hashlib
import hmac
import json
import logging
import os
from pathlib import Path
import re
import secrets
import signal
import sqlite3
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit

from aiohttp import ClientError, ClientSession, ClientTimeout, TraceConfig, WSMsgType, web

MAX_REPORT = 2 * 1024 * 1024
MAX_SNAPSHOT = 32 * 1024 * 1024
METHODS = dict(config="GET", user="GET", alivelist="GET",
               push="POST", alive="POST", status="POST")
LOG = logging.getLogger("mx-node")


def validated_url(value, scheme):
    url = urlsplit(value)
    if (url.scheme != scheme or not url.hostname or url.username is not None
            or url.password is not None or url.query or url.fragment):
        raise ValueError(f"required a {scheme} URL without credentials, query or fragment")
    return url


def load_config(path):
    config = json.loads(path.read_text(encoding="utf-8-sig"))
    panel = config["panel"]
    validated_url(panel["api_host"], "https")
    if type(panel["node_id"]) is not int or panel["node_id"] <= 0:
        raise ValueError("panel.node_id must be a positive integer")
    if not isinstance(panel["api_key"], str) or not panel["api_key"].strip():
        raise ValueError("panel.api_key must contain the panel server token")
    if config.get("panels"):
        raise ValueError("use one configuration and service per node")
    if options := config.get("bridge"):
        if options.get("ws_url"):
            validated_url(options["ws_url"], "wss")
    return config


class Bridge:
    def __init__(self, config, session, state_dir):
        self.session = session
        self.panel = config["panel"]
        self.options = config.get("bridge", {})
        self.base = self.panel["api_host"].rstrip("/")
        self.node_id = str(self.panel["node_id"])
        self.node_type = self.panel["node_type"]
        self.credentials = dict(token=self.panel["api_key"], node_id=self.node_id,
                                node_type=self.node_type)
        if machine_id := self.options.get("machine_id"):
            self.credentials["machine_id"] = str(machine_id)
        self.api_prefix = ("/api/v2/server/" if machine_id
                           else "/api/v1/server/UniProxy/")
        self.local_token = secrets.token_hex(32)
        self.snapshot = None
        self.listener_settings = None
        self.network = None
        self.restart_worker = asyncio.Event()
        self.changed = asyncio.Event()
        self.closed = False
        self.websocket_reports = False
        self.report_lock = asyncio.Lock()
        self.queue = sqlite3.connect(state_dir / f"traffic-{self.node_id}.sqlite3")
        self.queue.execute("PRAGMA synchronous=FULL")
        self.queue.execute("""CREATE TABLE IF NOT EXISTS outbox (
            seq INTEGER PRIMARY KEY, report_id TEXT UNIQUE NOT NULL, body TEXT NOT NULL
        )""")
        # Keep a persisted backlog bound to the original panel and protocol.
        self.queue.execute("CREATE TABLE IF NOT EXISTS binding (owner TEXT NOT NULL)")
        owner = self.base + "|" + self.node_type
        saved = self.queue.execute("SELECT owner FROM binding").fetchone()
        if saved is not None and saved[0] != owner:
            self.queue.close()
            raise ValueError("state directory belongs to a different panel or protocol")
        if saved is None:
            self.queue.execute("INSERT INTO binding VALUES (?)", (owner,))
        self.queue.commit()

    def record_listener_settings(self, data):
        fields = (
            "protocol", "server_port", "listen_ip", "network", "tls",
            "tls_settings", "server_name", "networkSettings", "network_settings", "cert_config",
        )
        settings = tuple(data.get(field) for field in fields)
        if self.listener_settings is not None and settings != self.listener_settings:
            self.restart_worker.set()
        self.listener_settings = settings
        self.network = data.get("network")

    def apply_snapshot(self, data):
        if self.valid_config(data):
            self.snapshot = data
            self.record_listener_settings(data)
            return True
        return False

    def config_response(self, data, request):
        self.record_listener_settings(data)
        data = dict(data)
        data["base_config"] = {"pull_interval": 10, "push_interval": 15}
        payload = json.dumps(data, separators=(",", ":"), sort_keys=True).encode()
        etag = '"' + hashlib.sha256(payload).hexdigest() + '"'
        if request.headers.get("If-None-Match") == etag:
            return web.Response(status=304, headers={"ETag": etag})
        return web.Response(body=payload, content_type="application/json",
                            headers={"ETag": etag})

    async def handle(self, request):
        if (not hmac.compare_digest(request.query.get("token", "").encode(),
                                    self.local_token.encode())
                or request.query.get("node_id") != self.node_id):
            raise web.HTTPUnauthorized()
        endpoint = request.match_info["endpoint"]
        if METHODS.get(endpoint) != request.method:
            raise web.HTTPNotFound()
        data = None
        if request.method == "POST":
            try:
                data = await request.json()
                if not isinstance(data, dict):
                    raise ValueError()
                for field in ("token", "node_id", "node_type", "machine_id"):
                    data.pop(field, None)
            except (ValueError, UnicodeError):
                raise web.HTTPBadRequest(text="invalid report") from None

        if endpoint == "push":
            if data:
                if len(data) > 50000 or any(not re.fullmatch(r"[1-9][0-9]{0,18}", uid)
                       or int(uid) >= 2**63
                       or not isinstance(row, list) or len(row) != 2
                       or any(type(value) is not int or not 0 <= value < 2**63
                              for value in row) for uid, row in data.items()):
                    raise web.HTTPBadRequest(text="invalid traffic counters")
                (size,) = self.queue.execute(
                    "SELECT coalesce(sum(length(body)), 0) FROM outbox").fetchone()
                body = json.dumps(data, separators=(",", ":"))
                if size + len(body) > 128 * MAX_REPORT:
                    raise web.HTTPServiceUnavailable(text="traffic backlog is full")
                with self.queue:
                    self.queue.execute("INSERT INTO outbox(report_id, body) VALUES (?, ?)",
                                       (secrets.token_hex(16), body))
                self.changed.set()
            return web.json_response({"data": True})

        if endpoint == "config" and self.snapshot is not None:
            return self.config_response(self.snapshot, request)

        headers = {}
        if endpoint != "config" and (etag := request.headers.get("If-None-Match")):
            headers["If-None-Match"] = etag
        try:
            async with self.session.request(
                request.method, self.base + self.api_prefix + endpoint,
                params=self.credentials, json=data, headers=headers, allow_redirects=False,
            ) as response:
                if response.status not in (200, 304):
                    LOG.warning("Panel %s returned HTTP %s", endpoint, response.status)
                    raise web.HTTPBadGateway(text="panel rejected request")
                if endpoint == "config":
                    data = await response.json()
                    if self.snapshot is not None:
                        data = self.snapshot
                    if not self.valid_config(data):
                        raise web.HTTPBadGateway(text="invalid panel configuration")
                    return self.config_response(data, request)
                payload = bytearray()
                async for chunk in response.content.iter_chunked(65536):
                    payload.extend(chunk)
                    if len(payload) > MAX_SNAPSHOT:
                        raise web.HTTPBadGateway(text="oversized panel response")
                headers = {"ETag": response.headers["ETag"]} if "ETag" in response.headers else {}
                return web.Response(status=response.status, body=bytes(payload),
                                    headers=headers, content_type="application/json")
        except (asyncio.TimeoutError, ClientError, ValueError, OSError) as error:
            LOG.warning("Panel %s failed (%s)", endpoint, type(error).__name__)
            raise web.HTTPBadGateway(text="panel unavailable") from None

    def valid_config(self, data):
        return (isinstance(data, dict) and data.get("protocol") == self.node_type
                and type(data.get("server_port")) is int and 1 <= data["server_port"] <= 65535)

    def pending_report(self):
        return self.queue.execute(
            "SELECT report_id, body FROM outbox ORDER BY seq LIMIT 1").fetchone()

    def acknowledge_report(self, report_id):
        if not self.closed:
            with self.queue:
                self.queue.execute("DELETE FROM outbox WHERE report_id=?", (report_id,))

    async def send_reports(self, socket, acknowledgements):
        self.websocket_reports = True
        try:
            while not self.closed:
                async with self.report_lock:
                    if self.closed:
                        return
                    row = self.pending_report()
                    if row:
                        report_id, body = row
                        data = {"report_id": report_id, "traffic": json.loads(body)}
                        if self.options.get("machine_id"):
                            data["node_id"] = int(self.node_id)
                        await socket.send_json({"event": "report.traffic", "data": data})
                        deadline = asyncio.get_running_loop().time() + 20
                        while True:
                            remaining = max(0, deadline - asyncio.get_running_loop().time())
                            ack = await asyncio.wait_for(acknowledgements.get(), remaining)
                            if ack.get("report_id") == report_id:
                                if ack.get("accepted") is not True:
                                    raise RuntimeError("panel declined traffic")
                                break
                        self.acknowledge_report(report_id)
                    else:
                        self.changed.clear()
                if row is None:
                    await self.changed.wait()
        finally:
            self.websocket_reports = False

    async def send_https_reports(self):
        # Allow the initial WebSocket handshake to complete before taking over.
        await asyncio.sleep(3)
        delay = 1
        while not self.closed:
            try:
                async with self.report_lock:
                    if self.closed:
                        return
                    if not self.websocket_reports and (row := self.pending_report()):
                        report_id, body = row
                        async with self.session.post(
                            self.base + "/api/v2/server/report", params=self.credentials,
                            json={"report_id": report_id, "traffic": json.loads(body)},
                            allow_redirects=False,
                        ) as response:
                            result = await response.json() if response.status == 200 else None
                            if not isinstance(result, dict) or result.get("data") is not True:
                                LOG.warning("HTTPS traffic report awaiting acknowledgement (HTTP %s)",
                                            response.status)
                                raise RuntimeError("HTTPS report not acknowledged")
                        self.acknowledge_report(report_id)
                        delay = 1
                        continue
                await asyncio.sleep(1)
            except (asyncio.TimeoutError, ClientError, OSError, RuntimeError, ValueError) as error:
                LOG.warning("HTTPS traffic report will retry (%s)", type(error).__name__)
                await asyncio.sleep(delay)
                delay = min(delay * 2, 60)

    async def read_panel(self, socket, acknowledgements):
        async for message in socket:
            if message.type != WSMsgType.TEXT:
                continue
            packet = message.json()
            event, data = packet.get("event"), packet.get("data")
            if event == "ping":
                await socket.send_json({"event": "pong"})
            elif event == "sync.config" and isinstance(data, dict):
                config = data.get("config")
                if (str(data.get("node_id", self.node_id)) == self.node_id
                        and self.apply_snapshot(config)):
                    LOG.info("Received configuration for node %s", self.node_id)
            elif event == "report.traffic.ack" and isinstance(data, dict):
                if not acknowledgements.full():
                    acknowledgements.put_nowait(data)
        raise ConnectionError("panel WebSocket closed")

    async def websocket(self):
        delay = 2
        while True:
            try:
                ws_url = self.options.get("ws_url")
                if not ws_url:
                    async with self.session.get(
                        self.base + "/api/v2/server/handshake", params=self.credentials,
                        allow_redirects=False,
                    ) as response:
                        response.raise_for_status()
                        ws = (await response.json()).get("websocket", {})
                        if not ws.get("enabled"):
                            raise RuntimeError("WebSocket disabled at panel")
                        ws_url = ws["ws_url"]
                destination = validated_url(ws_url, "wss")
                origin = validated_url(self.base, "https")
                if not self.options.get("ws_url") and (
                    destination.hostname, destination.port or 443
                ) != (origin.hostname, origin.port or 443):
                    raise ValueError("set bridge.ws_url explicitly for a different WebSocket host")
                async with self.session.ws_connect(
                    ws_url, params={"token": self.panel["api_key"], "node_id": self.node_id},
                    heartbeat=25, max_msg_size=MAX_SNAPSHOT,
                ) as socket:
                    first = await asyncio.wait_for(socket.receive_json(), timeout=12)
                    if (first.get("event") != "auth.success"
                            or str(first.get("data", {}).get("node_id")) != self.node_id):
                        raise RuntimeError("WebSocket authentication rejected")
                    acknowledgements = asyncio.Queue(maxsize=16)
                    tasks = [asyncio.create_task(self.read_panel(socket, acknowledgements))]
                    if first["data"].get("traffic_report_ack") is True:
                        tasks.append(asyncio.create_task(self.send_reports(socket, acknowledgements)))
                        LOG.info("WebSocket connected with traffic acknowledgements")
                    else:
                        LOG.warning("Panel WebSocket traffic acknowledgements unavailable; using HTTPS reports")
                    delay = 2
                    try:
                        done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
                        for task in done:
                            task.result()
                    finally:
                        for task in tasks:
                            task.cancel()
                        await asyncio.gather(*tasks, return_exceptions=True)
            except Exception as error:
                LOG.warning("WebSocket unavailable (%s); reconnect in %ss", type(error).__name__, delay)
            finally:
                self.snapshot = None
            await asyncio.sleep(delay)
            delay = min(delay * 2, 60)


async def reject_redirect(session, context, params):
    raise ClientError("panel redirects are disabled")


# Only these exact builds reject plain MX TCP (exit 23). The digest identifies
# the required architecture even when the worker runs under emulation.
TCP_COMPAT_ARCH = {
    "06af74828d641aa4a08fd9b253abee43ce562481d017d0e7232c003cff711203": "amd64",  # 20261216
    "dfed4ddc0d65debfb297b1b16e2a8be90ba1a42c4600b6d60d88f42e4f3dcf53": "amd64",  # 20261221
    "d74a10433e4012f721c2272ad282dc2e52f31d37c000ecda01e596f080239607": "arm64",  # 20261221
    "f145b1710245b47229d34136cd0921721e6fd1a4df2dc5e2b88168b98cd176f8": "amd64",  # 20261228
    "6e442c2993ddd5da33e04a0c6c65ccb1c527755ab95d1ddfa12db9d4f317dd60": "arm64",  # 20261228
}
TCP_SHA256 = {
    "amd64": "f234551583bd56e84f874997252885eb16282fec739fc6bb21f161a00bee42b0",
    "arm64": "3f72405e101d9c1b288fdac76771cfdfde72934624a10507e86a4012db65cad6",
}
TCP_URL = ("https://github.com/Furina-Lee/MX-WebSocket-Node/releases/download/"
           "mx-node-20261208/mx-proxy-node-linux-")
tcp_lock = asyncio.Lock()


def kernel_digest(path):
    if path.is_symlink() or not path.is_file():
        return None
    with path.open("rb") as f:
        sha = hashlib.sha256()
        for chunk in iter(lambda: f.read(262144), b""):
            sha.update(chunk)
        return sha.hexdigest()


def tcp_kernel(directory, arch):
    digest = TCP_SHA256[arch]
    # Existing updaters install only the primary kernel. Cache one verified
    # copy per instance, with no panel credentials in the download process.
    cached = directory / "proxy-node-20261208"
    if kernel_digest(cached) == digest and os.access(cached, os.X_OK):
        return cached
    LOG.info("Downloading MX TCP compatibility kernel 20261208")
    with tempfile.TemporaryDirectory(dir=directory) as tmp:
        candidate = Path(tmp) / "proxy-node"
        subprocess.run(["curl", "-q", "-fsSL", "--proto", "=https", "--proto-redir", "=https",
                        "--connect-timeout", "10", "--max-time", "45", "--max-filesize", "8388608",
                        "-o", str(candidate), "--", TCP_URL + arch], check=True, timeout=50)
        if kernel_digest(candidate) != digest:
            raise ValueError("MX TCP kernel digest mismatch")
        candidate.chmod(0o700)
        candidate.replace(cached)
    return cached


async def run_worker(bridge, executable, config_file, state_dir, env):
    compatibility = None
    while True:
        bridge.restart_worker.clear()
        binary = executable
        if bridge.node_type == "mx" and bridge.network == "tcp":
            if compatibility is None:
                compatibility = TCP_COMPAT_ARCH.get(await asyncio.to_thread(kernel_digest, executable), "")
            if compatibility:
                directory = state_dir.parent if bridge.options.get("machine_id") else state_dir
                async with tcp_lock:
                    binary = await asyncio.to_thread(tcp_kernel, directory, compatibility)
                if bridge.restart_worker.is_set():
                    continue
                LOG.info("Node %s using MX TCP compatibility kernel 20261208", bridge.node_id)
        worker = await asyncio.create_subprocess_exec(
            str(binary), "-c", str(config_file), cwd=state_dir, env=env)
        exited = asyncio.create_task(worker.wait())
        changed = asyncio.create_task(bridge.restart_worker.wait())
        try:
            done, _ = await asyncio.wait((exited, changed), return_when=asyncio.FIRST_COMPLETED)
            if changed not in done:
                # Without a WebSocket snapshot the first config arrives via
                # the worker itself. Retry just once for a known TCP mismatch.
                if (exited.result() == 23 and bridge.node_type == "mx" and bridge.network == "tcp"
                        and binary == executable and compatibility is None):
                    compatibility = TCP_COMPAT_ARCH.get(await asyncio.to_thread(kernel_digest, executable), "")
                    if compatibility:
                        continue
                return exited.result()
            LOG.info("Node %s listener configuration changed; restarting proxy-node", bridge.node_id)
        finally:
            changed.cancel()
            await asyncio.gather(changed, return_exceptions=True)
            if worker.returncode is None:
                with contextlib.suppress(ProcessLookupError):
                    worker.terminate()
                try:
                    await asyncio.wait_for(asyncio.shield(exited), 8)
                except asyncio.TimeoutError:
                    with contextlib.suppress(ProcessLookupError):
                        worker.kill()
            await exited


async def run(path, config=None, bridges=None, snapshots=None):
    if config is None:
        config = load_config(path)
    state_dir = Path(config.get("bridge", {}).get("state_dir", path.parent / "state")).resolve()
    state_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    executable = Path(config.get("bridge", {}).get("binary", path.parent / "proxy-node")).resolve()
    if not executable.is_file() or not os.access(executable, os.X_OK):
        raise ValueError("bridge.binary must point to an executable proxy-node")
    trace = TraceConfig()
    trace.on_request_redirect.append(reject_redirect)
    async with ClientSession(timeout=ClientTimeout(total=15), trace_configs=[trace],
                             headers={"User-Agent": "MX-WebSocket-Node/1.0"}) as session:
        bridge = Bridge(config, session, state_dir)
        app = web.Application(client_max_size=MAX_REPORT)
        for prefix in ("/api/v1/server/UniProxy/", "/api/v2/server/"):
            app.router.add_route("*", prefix + "{endpoint}", bridge.handle)
        runner = web.AppRunner(app, access_log=None)
        await runner.setup()
        site = web.TCPSite(runner, "127.0.0.1", 0)
        config_file = state_dir / "worker.json"
        ws_task = https_task = None
        try:
            await site.start()
            https_task = asyncio.create_task(bridge.send_https_reports())
            port = runner.addresses[0][1]
            worker_config = {key: value for key, value in config.items() if key != "bridge"}
            worker_config["panel"] = dict(config["panel"], api_host=f"http://127.0.0.1:{port}",
                                          api_key=bridge.local_token, pull_interval=10,
                                          push_interval=15)
            temp = state_dir / "worker.json.tmp"
            temp.write_text(json.dumps(worker_config), encoding="utf-8")
            temp.replace(config_file)
            if bridges is None:
                ws_task = asyncio.create_task(bridge.websocket())
            else:
                node_id = int(bridge.node_id)
                bridges[node_id] = bridge
                bridge.apply_snapshot(snapshots.get(node_id))
            env = {key: os.environ[key] for key in ("PATH", "TZ", "LANG") if key in os.environ}
            env["HOME"] = str(state_dir)
            return await run_worker(bridge, executable, config_file, state_dir, env)
        finally:
            tasks = [task for task in (ws_task, https_task) if task is not None]
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            if bridges is not None:
                bridges.pop(int(bridge.node_id), None)
            await runner.cleanup()
            bridge.closed = True
            bridge.changed.set()
            bridge.queue.close()
            config_file.unlink(missing_ok=True)


async def main():
    task = asyncio.current_task()
    asyncio.get_running_loop().add_signal_handler(signal.SIGTERM, task.cancel)
    path = Path(sys.argv[1]).resolve()
    config = json.loads(path.read_text(encoding="utf-8-sig"))
    if config.get("machine"):
        from machine import run_machine
        return await run_machine(path, config)
    return await run(path)


if __name__ == "__main__":
    os.umask(0o077)
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    if len(sys.argv) != 2:
        sys.exit("Usage: python3 mx_node.py /absolute/path/config.json")
    try:
        sys.exit(asyncio.run(main()))
    except asyncio.CancelledError:
        sys.exit(0)
    except Exception as error:
        LOG.error("Node startup failed (%s)", type(error).__name__)
        sys.exit(1)
