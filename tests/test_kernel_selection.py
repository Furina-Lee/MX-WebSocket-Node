"""Check digest-scoped TCP compatibility without running downloaded code."""
import hashlib
from pathlib import Path
import re
import tempfile
import unittest
from unittest.mock import patch

import mx_node


class KernelSelectionTest(unittest.TestCase):
    def test_installer_digests_select_the_correct_compatibility_build(self):
        installer = (Path(__file__).resolve().parents[1] / "install.sh").read_text(encoding="utf8")
        pins = re.findall(r"kernel_arch=(\w+)\s+kernel_sha256=([a-f0-9]{64})", installer)
        self.assertEqual(sorted(arch for arch, _ in pins), ["amd64", "arm64"])
        for arch, digest in pins:
            self.assertEqual(mx_node.TCP_COMPAT_ARCH[digest], arch)

    def test_previous_tcp_compatibility_builds_remain_recognized(self):
        previous = {
            "06af74828d641aa4a08fd9b253abee43ce562481d017d0e7232c003cff711203": "amd64",  # 20261216
            "dfed4ddc0d65debfb297b1b16e2a8be90ba1a42c4600b6d60d88f42e4f3dcf53": "amd64",  # 20261221
            "d74a10433e4012f721c2272ad282dc2e52f31d37c000ecda01e596f080239607": "arm64",  # 20261221
        }
        for digest, arch in previous.items():
            self.assertEqual(mx_node.TCP_COMPAT_ARCH[digest], arch)

    def test_wrong_architecture_and_corruption_never_replace_a_cached_kernel(self):
        digests = {arch: hashlib.sha256(arch.encode()).hexdigest() for arch in ("amd64", "arm64")}
        with tempfile.TemporaryDirectory() as tmp, patch.object(mx_node, "TCP_SHA256", digests):
            directory = Path(tmp)
            cached = directory / "proxy-node-20261208"
            cached.write_bytes(b"amd64")
            cached.chmod(0o700)
            self.assertNotIn(mx_node.kernel_digest(cached), mx_node.TCP_COMPAT_ARCH)

            def download(args, **kwargs):
                self.assertEqual(args[-1], mx_node.TCP_URL + "arm64")
                Path(args[args.index("-o") + 1]).write_bytes(payload)

            with patch.object(mx_node.subprocess, "run", side_effect=download) as curl:
                payload = b"corrupt"
                with self.assertRaisesRegex(ValueError, "digest mismatch"):
                    mx_node.tcp_kernel(directory, "arm64")
                self.assertEqual(cached.read_bytes(), b"amd64")
                payload = b"arm64"
                self.assertEqual(mx_node.tcp_kernel(directory, "arm64"), cached)
                self.assertEqual(cached.read_bytes(), b"arm64")
                self.assertEqual(mx_node.tcp_kernel(directory, "arm64"), cached)
                self.assertEqual(curl.call_count, 2)
