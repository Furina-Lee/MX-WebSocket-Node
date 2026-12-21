"""Exercise released Linux amd64 and arm64 binaries in an isolated network namespace."""
import asyncio
import json
import logging
import os
from pathlib import Path
import platform
import tempfile

from aiohttp import web

import mx_node


def settings(port, network):
    transport = {}
    if network == "mc1":
        transport = {"host": "localhost", "path": "/test", "mode": "auto"}
    if network == "mundordp":
        transport = {"username": "MundoUser"}
    return dict(protocol="mx", host="localhost", server_name="localhost", tls=1,
                tls_settings={"server_name": "localhost"}, network=network,
                listen_ip="127.0.0.1", server_port=port, networkSettings=transport,
                network_settings=transport)


def listener(port):
    sockets = set()
    for table in [Path("/proc/net/tcp"), Path("/proc/net/tcp6")]:
        if table.exists():
            for row in table.read_text().splitlines()[1:]:
                fields = row.split()
                if fields[1].endswith(f":{port:04X}") and fields[3] == "0A":
                    sockets.add("socket:[" + fields[9] + "]")
    if sockets:
        for proc in Path("/proc").glob("[0-9]*"):
            try:
                if any(os.readlink(fd) in sockets for fd in (proc / "fd").iterdir()):
                    return (proc / "exe").resolve().name
            except OSError:
                pass


async def test(root):
    arch = {"x86_64": "amd64", "aarch64": "arm64"}[platform.machine()]
    assert mx_node.TCP_COMPAT_ARCH[mx_node.kernel_digest(Path("candidate"))] == arch
    assert mx_node.kernel_digest(Path("old")) == mx_node.TCP_SHA256[arch]
    profiles = {1: settings(24443, "mc1"), 2: settings(24444, "tcp")}
    seen = set()

    async def panel(request):
        node = int(request.query["node_id"])
        assert request.query["machine_id"] == "88" and request.query["token"] == "local-test"
        endpoint = request.match_info["endpoint"]
        seen.add((node, endpoint))
        if endpoint == "config":
            return web.json_response(profiles[node])
        if endpoint == "user":
            return web.json_response({"users": [
                dict(id=1, uuid="a4b57bd9-05b4-4854-b367-02307494ae63", speed_limit=0, device_limit=0)
            ]})
        if endpoint == "alivelist":
            return web.json_response({"alive": {}})
        return web.json_response({"data": True})

    app = web.Application()
    app.router.add_route("*", "/api/v2/server/{endpoint}", panel)
    runner = web.AppRunner(app, access_log=None)
    await runner.setup()
    await web.TCPSite(runner, "127.0.0.1", 0).start()
    bridges = {}
    tasks = []
    try:
        async def verify(node, binary):
            profile = profiles[node]
            for _ in range(100):
                for task in tasks:
                    if task.done():
                        raise RuntimeError(f"Worker stopped with status {task.result()}")
                if ((node, "user") in seen and listener(profile["server_port"]) == binary):
                    print("Listening", node, profile["network"], binary, flush=True)
                    return
                await asyncio.sleep(0.1)
            raise RuntimeError(f"Node {node} failed to listen using {binary}, received {seen}")

        for node in profiles:
            state = root / f"{node}-mx"
            cfg = json.loads(Path("config.example.json").read_text())
            cfg["panel"].update(api_host=f"http://127.0.0.1:{runner.addresses[0][1]}",
                                api_key="local-test", node_id=node,
                                node_config_defaults_path=str(Path("node_config.defaults.json").resolve()))
            cfg["bridge"].update(machine_id=88, state_dir=str(state), binary=str(Path("candidate").resolve()))
            cfg["mundoproxy"].update(asset_path=str(state), listen_ip="127.0.0.1")
            cfg["cert"].update(cert_file=str(state / "cert.pem"), key_file=str(state / "key.pem"))
            tasks.append(asyncio.create_task(mx_node.run(root, cfg, bridges, {})))
        await verify(1, "candidate")
        await verify(2, "proxy-node-20261208")
        assert {(1, "config"), (2, "config")} <= seen
        for port, network in enumerate(["mundordp", "ws", "xhttp", "tcp", "mc1"], 24445):
            profiles[1] = settings(port, network)
            seen.discard((1, "user"))
            assert bridges[1].apply_snapshot(profiles[1])
            await verify(1, "proxy-node-20261208" if network == "tcp" else "candidate")
            await verify(2, "proxy-node-20261208")
        await asyncio.sleep(1)
        await verify(1, "candidate")
        assert (root / "requests").read_text().splitlines() == [mx_node.TCP_URL + arch]
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        await runner.cleanup()


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        # Supply the previous release offline. Never contact a real panel.
        curl = root / "curl"
        curl.write_text('#!/bin/sh\nset -eu\nfor url do :; done\necho "$url" >> "' + tmp + '/requests"\n'
                        'while [ "$1" != "-o" ]; do shift; done\ncp /src/old "$2"\n')
        curl.chmod(0o700)
        os.environ["PATH"] = tmp + ":" + os.environ["PATH"]
        asyncio.run(test(root))
