"""scripts/gen-secrets.py 的单元测试（标准库 unittest，无第三方依赖）。

运行：python3 -m unittest discover -s scripts/tests -v
https://docs.python.org/3/library/unittest.html
"""

from __future__ import annotations

import base64
import hashlib
import importlib.util
import json
import stat
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent.parent / "gen-secrets.py"


def load_module():
        # 文件名带连字符，不能直接 import；按路径加载
        spec = importlib.util.spec_from_file_location("gen_secrets", SCRIPT)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod


class GenSecretsTest(unittest.TestCase):
        def setUp(self) -> None:
                self.mod = load_module()
                self.tmp = tempfile.TemporaryDirectory()
                root = Path(self.tmp.name)
                (root / "deploy" / "compose" / "rabbitmq").mkdir(parents=True)
                self.env = root / "deploy" / "compose" / ".env"
                self.users = root / "deploy" / "compose" / "rabbitmq" / "users.local.json"
                for name, value in (("ROOT", root), ("ENV_FILE", self.env), ("RABBIT_USERS", self.users)):
                        p = mock.patch.object(self.mod, name, value)
                        p.start()
                        self.addCleanup(p.stop)

        def tearDown(self) -> None:
                self.tmp.cleanup()

        def run_main(self, *argv: str) -> int:
                with mock.patch.object(sys, "argv", ["gen-secrets.py", *argv]), mock.patch("builtins.print"):
                        return self.mod.main()

        def test_rabbit_hash_matches_rabbitmq_sha256_scheme(self) -> None:
                raw = base64.b64decode(self.mod.rabbit_hash("s3cret"))
                salt, digest = raw[:4], raw[4:]
                self.assertEqual(len(raw), 36)  # 4 字节盐 + 32 字节 SHA-256
                self.assertEqual(digest, hashlib.sha256(salt + b"s3cret").digest())

        def test_generates_every_key_with_url_safe_values(self) -> None:
                self.assertEqual(self.run_main(), 0)
                env = self.mod.read_env(self.env)
                expected = {
                        "POSTGRES_PASSWORD",
                        "RABBITMQ_USER",
                        "RABBITMQ_PASSWORD",
                        "PAYMENT_HMAC_SECRET",
                        "GRAFANA_ADMIN_PASSWORD",
                        "LOADTEST_KEY",
                        "REPLICATION_PASSWORD",
                        "PATRONI_RESTAPI_PASSWORD",
                        "REDIS_PASSWORD",
                        "RABBITMQ_ERLANG_COOKIE",
                } | {f"DB_PASSWORD_{r.upper()}" for r in self.mod.DB_ROLES}
                self.assertEqual(set(env), expected)
                for k, v in env.items():
                        # 值会直接拼进 DSN / AMQP URL，不能含需要 URL 编码的字符
                        self.assertRegex(v, r"^[A-Za-z0-9-]+$", k)
                self.assertEqual(stat.S_IMODE(self.env.stat().st_mode), 0o600)

        def test_idempotent_keeps_existing_values_and_fills_missing(self) -> None:
                self.env.write_text("# comment\nPOSTGRES_PASSWORD=keepme\n")
                self.run_main()
                first = self.mod.read_env(self.env)
                self.assertEqual(first["POSTGRES_PASSWORD"], "keepme")
                self.run_main()
                self.assertEqual(self.mod.read_env(self.env), first)

        def test_rotate_replaces_values(self) -> None:
                self.run_main()
                before = self.mod.read_env(self.env)
                self.run_main("--rotate")
                after = self.mod.read_env(self.env)
                self.assertNotEqual(before["PAYMENT_HMAC_SECRET"], after["PAYMENT_HMAC_SECRET"])
                self.assertEqual(after["RABBITMQ_USER"], "simple")

        def test_rabbitmq_users_definition_uses_password_from_env(self) -> None:
                self.run_main()
                env = self.mod.read_env(self.env)
                defs = json.loads(self.users.read_text())
                user = defs["users"][0]
                self.assertEqual(user["name"], "simple")
                self.assertEqual(user["hashing_algorithm"], "rabbit_password_hashing_sha256")
                raw = base64.b64decode(user["password_hash"])
                self.assertEqual(raw[4:], hashlib.sha256(raw[:4] + env["RABBITMQ_PASSWORD"].encode()).digest())
                self.assertNotIn(env["RABBITMQ_PASSWORD"], self.users.read_text())  # 定义文件里没有明文
                self.assertEqual(defs["permissions"][0]["vhost"], "/")


if __name__ == "__main__":
        unittest.main()
