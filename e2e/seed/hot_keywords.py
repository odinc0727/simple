#!/usr/bin/env python3
"""给 e2e/seed/sql/export-hot.sql 导出的 hot.json 补上搜索词（k6 graphql.js 的 search 用）。

搜索词取 e2e/seed/catalog_data.py 里每个叶子类目的商品主体词，整词 + 末两字（如“蓝牙耳机”“耳机”），
模拟用户既搜完整品名也搜短词。用法：hot_keywords.py e2e/loadtest/data/hot.json（原地改写）
"""

import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from catalog_data import LEAVES


def main(path: str) -> None:
        with open(path, encoding="utf-8") as f:
                d = json.load(f)
        words = set()
        for meta in LEAVES.values():
                for it in meta["items"]:
                        words.add(it)
                        words.add(it[-2:])
        d["keywords"] = sorted(words)
        with open(path, "w", encoding="utf-8") as f:
                json.dump(d, f, ensure_ascii=False)
        print({k: len(v) for k, v in d.items()})


if __name__ == "__main__":
        main(sys.argv[1])
