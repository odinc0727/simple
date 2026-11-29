"""e2e/seed（真实规模数据集生成器）的单元测试（标准库 unittest）。

检查：类目编码与迁移 0023 一致；UUIDv7 的版本/变体位与时间戳；同一种子两次生成逐字节相同；
small 规模生成结果的行数与 manifest 一致、外键（文件内）自洽、无真实个人信息格式。
运行：python3 -m unittest discover -s scripts/tests -v
"""

from __future__ import annotations

import hashlib
import json
import re
import subprocess
import sys
import tempfile
import unittest
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SEED = ROOT / "e2e" / "seed"
sys.path.insert(0, str(SEED))

import catalog_data
import gen_dataset

END = "2026-11-26T11:00:00Z"


def read_tsv(d: Path, table: str, manifest: dict):
        cols = manifest["tables"][table]["columns"]
        with open(d / f"{table}.tsv", encoding="utf-8") as f:
                for line in f:
                        yield dict(zip(cols, line.rstrip("\n").split("\t"), strict=True))


class TaxonomyTest(unittest.TestCase):
        def test_leaf_codes_match_migration_0023(self):
                sql = (ROOT / "platform" / "db" / "migrations" / "0023_catalog_taxonomy.sql").read_text(
                        encoding="utf-8"
                )
                rows = re.findall(r"\('([a-z_]+)',\s*(NULL|'[a-z_]+')", sql)
                parents = {c for c, p in rows if p == "NULL"}
                leaves = {c: p.strip("'") for c, p in rows if p != "NULL"}
                self.assertTrue(parents and leaves)
                # 生成器的每个叶子都必须在 0023 中、且挂在同一个一级类目下（否则外键 products_category_fk 加载失败）
                for code in catalog_data.LEAVES:
                        self.assertIn(code, leaves, code)
                        self.assertEqual(catalog_data.PARENT[code], leaves[code], code)
                self.assertEqual(set(catalog_data.BRANDS), parents)


class Uuid7Test(unittest.TestCase):
        def test_version_variant_and_timestamp(self):
                g = gen_dataset.Gen(1)
                t = 1_780_000_000.123
                u = uuid.UUID(g.uuid7(t))
                self.assertEqual(u.version, 7)
                self.assertEqual(u.variant, uuid.RFC_4122)
                self.assertEqual(u.int >> 80, int(t * 1000))
                self.assertLess(g.uuid7(t), g.uuid7(t + 0.002))  # 按时间递增（字符串序 = 字节序）


class GenerateSmallTest(unittest.TestCase):
        @classmethod
        def setUpClass(cls):
                cls.tmp = tempfile.TemporaryDirectory()
                cls.dirs = []
                for i in range(2):
                        d = Path(cls.tmp.name) / f"run{i}"
                        subprocess.run(
                                [
                                        sys.executable,
                                        str(SEED / "gen_dataset.py"),
                                        "--scale",
                                        "small",
                                        "--end",
                                        END,
                                        "--out",
                                        str(d),
                                ],
                                check=True,
                                stdout=subprocess.DEVNULL,
                        )
                        cls.dirs.append(d)
                cls.d = cls.dirs[0]
                cls.m = json.loads((cls.d / "manifest.json").read_text(encoding="utf-8"))

        @classmethod
        def tearDownClass(cls):
                cls.tmp.cleanup()

        def test_deterministic(self):
                for table in self.m["tables"]:
                        a, b = (hashlib.sha256((d / f"{table}.tsv").read_bytes()).hexdigest() for d in self.dirs)
                        self.assertEqual(a, b, table)

        def test_row_counts_match_manifest(self):
                for table, meta in self.m["tables"].items():
                        with open(self.d / f"{table}.tsv", "rb") as f:
                                self.assertEqual(sum(1 for _ in f), meta["rows"], table)
                self.assertEqual(self.m["tables"]["order_svc.orders"]["rows"], gen_dataset.SCALES["small"]["orders"])

        def test_foreign_keys_within_files(self):
                prods = {r["id"] for r in read_tsv(self.d, "catalog.products", self.m)}
                custs = {r["id"] for r in read_tsv(self.d, "catalog.customers", self.m)}
                orders = {}
                for r in read_tsv(self.d, "order_svc.orders", self.m):
                        orders[r["id"]] = r
                # 0008 的固定种子商品 / 客户不在文件里（已在库中），生成的引用必须落在“文件内 ∪ 固定种子”
                for r in read_tsv(self.d, "order_svc.orders", self.m):
                        self.assertTrue(
                                r["customer_id"] in custs or r["customer_id"].startswith("019abb00-0000-7000-8000-"), r
                        )
                seed_prefix = "019abb00-"
                for r in read_tsv(self.d, "order_svc.order_items", self.m):
                        self.assertIn(r["order_id"], orders)
                        self.assertTrue(r["product_id"] in prods or r["product_id"].startswith(seed_prefix), r)

        def test_uuid_time_matches_created_at(self):
                from datetime import datetime

                for i, r in enumerate(read_tsv(self.d, "order_svc.orders", self.m)):
                        if i % 997:
                                continue
                        ms = uuid.UUID(r["id"]).int >> 80
                        created = datetime.fromisoformat(r["created_at"].replace("+00", "+00:00"))
                        self.assertLess(abs(ms - created.timestamp() * 1000), 1000, r)

        def test_no_real_pii_shapes(self):
                for i, r in enumerate(read_tsv(self.d, "catalog.customers", self.m)):
                        if i > 2000:
                                break
                        self.assertRegex(r["email"], r"^user\d{7}@mail\.example\.org$")
