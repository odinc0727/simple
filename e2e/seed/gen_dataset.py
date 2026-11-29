#!/usr/bin/env python3
"""
接近真实电商的数据集生成器（只用标准库，固定随机种子 → 同样的参数每次生成完全相同的数据）。

  python3 e2e/seed/gen_dataset.py --scale medium --out /tmp/simple-seed-medium [--end 2026-11-26T10:00:00Z]

输出目录里每张表一个 COPY text 格式文件（<schema>.<table>.tsv）以及 manifest.json（列清单、行数、时间窗口）。
加载由 e2e/seed/seed-load.sh 完成（COPY 批量导入 → 校验外键/不变量 → VACUUM ANALYZE）。
生成的数据文件体积大（medium 约 2 GB），不入库；只入库生成器本身。

数据口径（详见 docs/db-performance.md「数据集」一节）：
  - 类目：0023 的两级类目树；商品名 = 虚构品牌 + 商品词 + 型号/规格/颜色；价格按叶子类目对数正态分布、取 x9 / x.9 尾数
  - 向量：一级类目中心 + 叶子偏移 + 商品词偏移 + 品牌偏移 + 小噪声 → 同类目 / 同类商品余弦距离近，推荐结果有语义
  - 仓库：真实中国城市坐标；客户：按城市常住人口加权分布，坐标在市中心周围正态散布
  - 订单：时间窗口内按 日增长趋势 × 周末 × 大促（618、双11、双12、年货节）× 日内曲线 抽样；
          商品按 Zipf(0.8) 热度 × 类目需求权重抽样；客户活跃度对数正态（少数客户贡献大部分订单）
  - 状态：约 4% 未支付超时取消、5% 支付失败取消、1.5% 支付后发货前取消，其余 已支付→已发货→已完成（受窗口末尾截断）
  - 事件：order.created / order.paid / order.cancelled、payment.succeeded / payment.failed 按真实链路写 outbox、
          各消费者 inbox、通知、预占、analytics 日聚合；1 天前已投递的 order outbox 已被归档到 order_svc.outbox_archive（与线上归档任务一致）；
          ops.jobs 按线上节奏回填（release_expired 每 30s、archive_outbox 每 60s）
  - 主键全部是 UUIDv7，时间戳部分等于该行的业务时间（RFC 9562 §5.7）
  - 个人信息全部虚构：姓名为常见姓 + 随机用字组合，邮箱在保留域名 example.org 下（RFC 2606）
"""

from __future__ import annotations

import argparse
import bisect
import json
import math
import os
import random
import sys
import time
import zlib
from datetime import UTC, datetime, timedelta, timezone

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from catalog_data import BRANDS, CITIES, FIXED_WAREHOUSE_IDS, GIVEN, LEAVES, PARENT, SERIES_WORDS, SURNAMES

SCALES = {
        #          SKU 数   客户数     订单数     历史月数
        "small": {"products": 2_000, "customers": 20_000, "orders": 30_000, "months": 2},
        "medium": {"products": 20_000, "customers": 200_000, "orders": 600_000, "months": 6},
        "large": {"products": 100_000, "customers": 1_000_000, "orders": 5_000_000, "months": 12},
}
KAFKA_PARTITIONS = 3
TOPIC = "simple.order-events"
LOCAL = timezone(timedelta(hours=8))  # 业务日历（大促、日内曲线）按北京时间


# ---------------------------------------------------------------------------
# 基础工具
# ---------------------------------------------------------------------------
class Gen:
        def __init__(self, seed: int):
                self.r = random.Random(seed)

        def uuid7(self, t: float) -> str:
                """UUIDv7：48 位毫秒时间戳 + 版本 7 + 74 位随机（RFC 9562 §5.7）"""
                r = self.r.getrandbits(74)
                n = (int(t * 1000) << 80) | (0x7 << 76) | ((r >> 62) << 64) | (0b10 << 62) | (r & ((1 << 62) - 1))
                h = f"{n:032x}"
                return f"{h[:8]}-{h[8:12]}-{h[12:16]}-{h[16:20]}-{h[20:]}"


def ts(t: float) -> str:
        s = int(t)
        g = time.gmtime(s)
        return f"{g[0]:04d}-{g[1]:02d}-{g[2]:02d} {g[3]:02d}:{g[4]:02d}:{g[5]:02d}.{int((t - s) * 1e6):06d}+00"


def esc(s: str) -> str:
        """COPY text 格式转义：反斜杠、制表符、换行"""
        return s.replace("\\", "\\\\").replace("\t", "\\t").replace("\n", "\\n")


def jdump(o) -> str:
        return esc(json.dumps(o, ensure_ascii=False, separators=(",", ":")))


def point(lon: float, lat: float) -> str:
        return f"SRID=4326;POINT({lon:.6f} {lat:.6f})"


def haversine_m(lon1, lat1, lon2, lat2) -> float:
        p1, p2 = math.radians(lat1), math.radians(lat2)
        dp, dl = p2 - p1, math.radians(lon2 - lon1)
        a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
        return 2 * 6371008.8 * math.asin(math.sqrt(a))


class Table:
        """一张表一个文件，按 COPY text 格式逐行写入"""

        def __init__(self, out: str, name: str, cols: list[str]):
                self.name, self.cols, self.rows = name, cols, 0
                self.f = open(os.path.join(out, f"{name}.tsv"), "w", encoding="utf-8", buffering=1 << 20)  # noqa: SIM115 -- 生命周期跨多次 add()，由 close() 关闭

        def add(self, *vals):
                self.f.write("\t".join("\\N" if v is None else str(v) for v in vals))
                self.f.write("\n")
                self.rows += 1

        def close(self):
                self.f.close()


def price_round(yuan: float) -> int:
        """价格尾数习惯：>=100 元取 x9 元；>=10 元取 x.9 元；否则取 x.9 / x.5 元。返回分"""
        if yuan >= 100:
                return (int(yuan / 10) * 10 + 9) * 100
        if yuan >= 10:
                return int(yuan) * 100 + 90
        return max(190, int(yuan) * 100 + (90 if yuan % 1 >= 0.5 else 50))


def weighted_cum(weights):
        cum, s = [], 0.0
        for w in weights:
                s += w
                cum.append(s)
        return cum, s


# ---------------------------------------------------------------------------
# 业务日历
# ---------------------------------------------------------------------------
HOURLY = [
        0.45,
        0.25,
        0.14,
        0.09,
        0.07,
        0.09,
        0.22,
        0.45,
        0.75,
        0.95,
        1.1,
        1.1,
        1.0,
        0.95,
        0.95,
        0.95,
        0.95,
        1.0,
        1.05,
        1.2,
        1.45,
        1.55,
        1.35,
        0.85,
]


def day_factor(d) -> float:
        """d：北京时间日期。大促与周末系数"""
        f = 1.12 if d.weekday() >= 5 else 1.0
        m, day = d.month, d.day
        if m == 6 and 1 <= day <= 17:
                f *= 1.25  # 618 预热
        if m == 6 and day == 18:
                f *= 3.2  # 618 当天
        if (m == 10 and day >= 31) or (m == 11 and day <= 10):
                f *= 1.3  # 双11 预售 / 预热
        if m == 11 and day == 11:
                f *= 5.5  # 双11 当天
        if m == 12 and day == 12:
                f *= 2.0  # 双12
        if m == 1 and 10 <= day <= 25:
                f *= 1.3  # 年货节
        return f


def hour_weights(d):
        w = list(HOURLY)
        if (d.month, d.day) in ((11, 11), (6, 18)):
                w[0] *= 7.0  # 零点开抢
                w[1] *= 3.0
                for h in (20, 21, 22, 23):
                        w[h] *= 1.4
        return w


def is_promo(d) -> bool:
        return (d.month, d.day) in ((11, 11), (6, 18), (12, 12))


# ---------------------------------------------------------------------------
def main() -> None:
        ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
        ap.add_argument("--scale", choices=sorted(SCALES), default="medium")
        ap.add_argument("--seed", type=int, default=20261126)
        ap.add_argument(
                "--end",
                help="数据时间窗口终点（UTC，ISO 8601）；默认当前时间取整到小时。同一 --end + --seed 结果完全一致",
        )
        ap.add_argument("--out", required=True)
        a = ap.parse_args()
        S = SCALES[a.scale]
        end = datetime.fromisoformat(a.end).timestamp() if a.end else int(time.time()) // 3600 * 3600
        end_dt = datetime.fromtimestamp(end, UTC)
        # 窗口起点：终点所在月往前推 months 个整月的 1 号（北京时间），保证每个月分区都有完整数据
        ld = end_dt.astimezone(LOCAL)
        y, m = ld.year, ld.month - S["months"]
        while m <= 0:
                y, m = y - 1, m + 12
        start = datetime(y, m, 1, tzinfo=LOCAL).timestamp()
        os.makedirs(a.out, exist_ok=True)
        g = Gen(a.seed)
        R = g.r
        t_begin = time.time()
        log = lambda *x: print(f"[{time.time() - t_begin:6.1f}s]", *x, file=sys.stderr, flush=True)

        T = {}

        def table(name, cols):
                T[name] = Table(a.out, name, cols)
                return T[name]

        # ---- 仓库 ----
        wh = []  # (id, code, lon, lat)
        t_wh = table("inventory_svc.warehouses", ["id", "code", "name", "location", "created_at"])
        for name, code, lon, lat, _pop, has in CITIES:
                if not has:
                        continue
                if code in FIXED_WAREHOUSE_IDS:
                        wid = FIXED_WAREHOUSE_IDS[code]
                else:
                        t0 = start - R.uniform(200, 900) * 86400
                        wid = g.uuid7(t0)
                        t_wh.add(wid, code, f"{name}仓", point(lon, lat), ts(t0))
                wh.append((wid, code, lon, lat))
        city_pop_cum, city_pop_total = weighted_cum([c[4] for c in CITIES])
        wh_pop = {c[1]: c[4] for c in CITIES}  # 仓库所在城市人口：铺货时大仓优先（见下方 stock）
        log(f"warehouses: {len(wh)}")

        # ---- 商品 ----
        leaves = list(LEAVES)
        leaf_cum, leaf_total = weighted_cum([LEAVES[c]["w"] ** 0.5 for c in leaves])  # SKU 数量与需求开方成正比
        dim = 8

        def gauss_vec(scale):
                return [R.gauss(0, scale) for _ in range(dim)]

        top_center = {t: gauss_vec(1.0) for t in BRANDS}
        leaf_center = {c: [x + y for x, y in zip(top_center[PARENT[c]], gauss_vec(0.6), strict=True)] for c in leaves}
        item_center = {
                (c, it): [x + y for x, y in zip(leaf_center[c], gauss_vec(0.3), strict=True)]
                for c in leaves
                for it in LEAVES[c]["items"]
        }
        brand_off = {(t, b): gauss_vec(0.12) for t in BRANDS for b in BRANDS[t]}

        n_prod = S["products"]
        ranks = list(range(1, n_prod + 1))
        R.shuffle(ranks)
        products = []  # (id, leaf, price_cents, active, weight, qty_profile)
        t_prod = table(
                "catalog.products",
                [
                        "id",
                        "sku",
                        "name",
                        "category",
                        "brand",
                        "price_cents",
                        "active",
                        "embedding",
                        "created_at",
                        "updated_at",
                ],
        )
        for i in range(n_prod):
                leaf = leaves[bisect.bisect_left(leaf_cum, R.random() * leaf_total)]
                meta = LEAVES[leaf]
                top = PARENT[leaf]
                brand = R.choice(BRANDS[top])
                item = R.choice(meta["items"])
                spec = R.choice(meta["specs"])
                extra = R.choice(meta["extra"]) if meta["extra"] else ""
                parts = [brand]
                if meta["series"]:
                        parts.append(
                                f"{R.choice(SERIES_WORDS)} {R.randint(1, 15)}{R.choice(['', ' Pro', ' SE', ' Plus'])}"
                        )
                parts += [item, spec, extra]
                name = " ".join(p for p in parts if p)
                med, sigma, lo, hi = meta["price"]
                yuan = min(hi, max(lo, med * math.exp(R.gauss(0, sigma))))
                price = price_round(yuan)
                active = R.random() >= 0.05  # 5% 已下架
                v = [
                        x + y + R.gauss(0, 0.06)
                        for x, y in zip(item_center[(leaf, item)], brand_off[(top, brand)], strict=True)
                ]
                norm = math.sqrt(sum(x * x for x in v)) or 1.0
                emb = "[" + ",".join("%.4f" % (x / norm) for x in v) + "]"
                created = start - R.uniform(30, 1000) * 86400
                updated = created + R.uniform(0, end - created) * R.random()
                pid = g.uuid7(created)
                sku = f"SKU{10_000_000 + i:08d}"
                # 热度：Zipf(0.8) 名次 × 叶子类目需求权重；下架商品热度打折
                w = meta["w"] / (ranks[i] ** 0.8) * (1.0 if active else 0.3)
                products.append([pid, leaf, price, active, w, meta["qty"]])
                t_prod.add(
                        pid, sku, esc(name), leaf, brand, price, "t" if active else "f", emb, ts(created), ts(updated)
                )
        prod_cum, prod_total = weighted_cum([p[4] for p in products])
        log(f"products: {n_prod}")

        # 铺货：热销品进更多仓（按名次分档），长尾只在 1~3 个仓
        stocked = []  # 每个商品：仓库下标集合
        for i in range(n_prod):
                pct = ranks[i] / n_prod
                if pct <= 0.01:
                        k = len(wh)
                elif pct <= 0.10:
                        k = R.randint(10, 16)
                elif pct <= 0.40:
                        k = R.randint(4, 8)
                else:
                        k = R.randint(1, 3)
                # 大仓优先、带随机性：按 人口×随机 排序取前 k
                order = sorted(range(len(wh)), key=lambda j: -wh_pop[wh[j][1]] * R.random())
                stocked.append(set(order[:k]))

        # ---- 订单时间与客户分配（第一遍：只决定时间和客户，用来推出客户注册时间）----
        days, dw = [], []
        d = datetime.fromtimestamp(start, LOCAL)
        span = end - start
        while d.timestamp() < end:
                growth = 0.85 + 0.30 * (d.timestamp() - start) / span
                days.append(d)
                dw.append(day_factor(d.date()) * growth)
                d += timedelta(days=1)
        day_cum, day_total = weighted_cum(dw)
        hour_cache = {}
        n_cust = S["customers"]
        act = [math.exp(R.gauss(0, 1.1)) for _ in range(n_cust)]  # 客户活跃度：对数正态
        cust_cum, cust_total = weighted_cum(act)
        n_ord = S["orders"]
        o_time, o_cust = [], []
        while len(o_time) < n_ord:
                di = bisect.bisect_left(day_cum, R.random() * day_total)
                dd = days[di]
                hw = hour_cache.get(di)
                if hw is None:
                        hw = hour_cache[di] = weighted_cum(hour_weights(dd.date()))
                h = bisect.bisect_left(hw[0], R.random() * hw[1])
                t = dd.timestamp() + h * 3600 + R.random() * 3600
                if t >= end:
                        continue
                o_time.append(t)
                o_cust.append(bisect.bisect_left(cust_cum, R.random() * cust_total))
        order_idx = sorted(range(n_ord), key=o_time.__getitem__)
        first_order = [None] * n_cust
        for i in order_idx:
                c = o_cust[i]
                if first_order[c] is None:
                        first_order[c] = o_time[i]
        log(f"order times: {n_ord}")

        # ---- 客户 ----
        t_cust = table("catalog.customers", ["id", "email", "name", "tier", "home", "created_at", "updated_at"])
        cust = []  # (id, lon, lat, wh_order)
        wh_xy = [(w[2], w[3]) for w in wh]
        for c in range(n_cust):
                ci = bisect.bisect_left(city_pop_cum, R.random() * city_pop_total)
                _name, _code, clon, clat, _pop, _has = CITIES[ci]
                lon = clon + R.gauss(0, 0.15)
                lat = clat + R.gauss(0, 0.12)
                fo = first_order[c]
                hi = (fo - 60) if fo is not None else end
                created = (
                        min(hi, start - R.uniform(0, 700) * 86400)
                        if R.random() < 0.7
                        else R.uniform(start - 700 * 86400, hi)
                )
                cid = g.uuid7(created)
                nm = R.choice(SURNAMES) + "".join(R.choice(GIVEN) for _ in range(R.choice((1, 2, 2))))
                tier = "vip" if R.random() < (0.15 if act[c] > 3 else 0.04) else "normal"
                t_cust.add(
                        cid, f"user{c + 1:07d}@mail.example.org", nm, tier, point(lon, lat), ts(created), ts(created)
                )
                # 仓库按（近似）距离排序，预占时取第一个有货的仓
                kx = math.cos(math.radians(lat))
                wo = sorted(range(len(wh)), key=lambda j: ((wh_xy[j][0] - lon) * kx) ** 2 + (wh_xy[j][1] - lat) ** 2)
                cust.append((cid, lon, lat, wo))
        log(f"customers: {n_cust}")

        # ---- 订单及其全部下游数据（第二遍）----
        t_ord = table(
                "order_svc.orders",
                [
                        "id",
                        "customer_id",
                        "status",
                        "subtotal_cents",
                        "discount_cents",
                        "total_cents",
                        "currency",
                        "pricing_degraded",
                        "idempotency_key",
                        "ship_to",
                        "created_at",
                        "updated_at",
                ],
        )
        t_item = table("order_svc.order_items", ["id", "order_id", "product_id", "quantity", "unit_price_cents"])
        t_hist = table(
                "order_svc.order_status_history",
                ["id", "order_id", "from_status", "to_status", "changed_at", "changed_by"],
        )
        ob_cols = [
                "id",
                "aggregate_type",
                "aggregate_id",
                "event_type",
                "payload",
                "headers",
                "status",
                "attempt_count",
                "available_at",
                "last_error",
                "created_at",
                "published_at",
                "kafka_published_at",
        ]
        t_ob = table("order_svc.outbox", ob_cols)
        t_arch = table("order_svc.outbox_archive", ob_cols)
        t_res = table(
                "inventory_svc.reservations",
                [
                        "id",
                        "order_id",
                        "product_id",
                        "warehouse_id",
                        "quantity",
                        "status",
                        "distance_m",
                        "expires_at",
                        "created_at",
                        "updated_at",
                ],
        )
        t_pay = table(
                "payment_svc.payments",
                ["id", "order_id", "amount_cents", "status", "provider", "provider_txn_id", "raw", "created_at"],
        )
        t_pob = table("payment_svc.outbox", ob_cols[:-1])
        t_inv_in = table("inventory_svc.inbox", ["event_id", "event_type", "received_at"])
        t_ord_in = table("order_svc.inbox", ["event_id", "event_type", "received_at"])
        t_ntf_in = table("notification_svc.inbox", ["event_id", "event_type", "received_at"])
        t_ana_in = table(
                "analytics_svc.inbox",
                ["event_id", "event_type", "topic", "kafka_partition", "kafka_offset", "received_at"],
        )
        t_ntf = table(
                "notification_svc.notifications",
                ["id", "order_id", "customer_id", "channel", "template", "payload", "status", "created_at"],
        )

        reserved = {}  # (商品下标, 仓库下标) → 已确认预占件数
        sold_units = [0] * n_prod
        wh_units = {}  # (商品下标, 仓库下标) → 历史出货件数（决定补货量）
        archive_by_min = {}  # 归档任务每分钟搬走的条数
        daily = {}  # analytics：(UTC 日, 事件类型) → [条数, 金额]
        kafka_off = [0] * KAFKA_PARTITIONS
        archive_cut = end - 86400
        status_count = {}
        lat = lambda mu, s: math.exp(R.gauss(math.log(mu), s))
        templates = {"order.created": "order_created", "order.paid": "order_paid", "order.cancelled": "order_cancelled"}

        def trace():
                return {"traceparent": f"00-{R.getrandbits(128):032x}-{R.getrandbits(64):016x}-01"}

        def order_event(t, oid, etype, payload, total):
                """写 order_svc.outbox（或归档）+ 下游各消费者 inbox / 通知 / analytics"""
                eid = g.uuid7(t)
                pub = t + lat(0.15, 0.6)
                kpub = t + lat(0.3, 0.6)
                row = (
                        eid,
                        "order",
                        oid,
                        etype,
                        jdump(payload),
                        jdump(trace()),
                        "published",
                        0,
                        ts(t),
                        None,
                        ts(t),
                        ts(pub),
                        ts(kpub),
                )
                if max(pub, kpub) < archive_cut:
                        t_arch.add(*row)
                        mi = int((max(pub, kpub) + 86400) // 60)
                        archive_by_min[mi] = archive_by_min.get(mi, 0) + 1
                else:
                        t_ob.add(*row)
                if etype in ("order.created", "order.cancelled"):
                        t_inv_in.add(eid, etype, ts(pub + lat(0.05, 0.8)))
                rt = pub + lat(0.08, 0.8)
                t_ntf_in.add(eid, etype, ts(rt))
                t_ntf.add(
                        g.uuid7(rt),
                        oid,
                        payload["customer_id"],
                        "email",
                        templates[etype],
                        jdump({"total_cents": total}),
                        "sent",
                        ts(rt),
                )
                p = zlib.crc32(oid.encode()) % KAFKA_PARTITIONS
                t_ana_in.add(eid, etype, TOPIC, p, kafka_off[p], ts(kpub + lat(0.2, 0.8)))
                kafka_off[p] += 1
                dk = (time.strftime("%Y-%m-%d", time.gmtime(kpub)), etype)
                agg = daily.setdefault(dk, [0, 0])
                agg[0] += 1
                agg[1] += total
                return eid

        for n, i in enumerate(order_idx):
                t0 = o_time[i]
                cid, clon, clat, wo = cust[o_cust[i]]
                oid = g.uuid7(t0)
                local_day = datetime.fromtimestamp(t0, LOCAL).date()
                # 明细：行数 1~5，商品按热度抽样且去重
                n_lines = bisect.bisect_left([0.55, 0.80, 0.92, 0.97, 1.0], R.random()) + 1
                lines, seen = [], set()
                for _ in range(n_lines * 2):
                        if len(lines) == n_lines:
                                break
                        pi = bisect.bisect_left(prod_cum, R.random() * prod_total)
                        if pi in seen:
                                continue
                        seen.add(pi)
                        p = products[pi]
                        if p[5] == "bulk":
                                q = bisect.bisect_left([0.5, 0.75, 0.87, 1.0], R.random()) + 1
                                if q == 4:
                                        q = R.randint(4, 6)
                        else:
                                q = bisect.bisect_left([0.88, 0.98, 1.0], R.random()) + 1
                        lines.append((pi, q))
                subtotal = sum(products[pi][2] * q for pi, q in lines)
                if is_promo(local_day):
                        disc = int(subtotal * R.uniform(0.05, 0.15)) // 100 * 100 if R.random() < 0.6 else 0
                else:
                        disc = int(subtotal * R.uniform(0.03, 0.10)) // 100 * 100 if R.random() < 0.2 else 0
                total = subtotal - disc
                # 状态流转（受窗口终点截断）
                r = R.random()
                trans = [(None, "created", t0)]
                pay = None  # (时间, 是否成功)
                cancel_reason = None
                if r < 0.04:
                        tc = t0 + 1800  # 30 分钟未支付自动取消
                        if tc < end:
                                trans.append(("created", "cancelled", tc))
                                cancel_reason = "payment_timeout"
                elif r < 0.09:
                        tp = t0 + lat(120, 0.8)
                        if tp < end:
                                pay = (tp, False)
                                trans.append(("created", "cancelled", tp + lat(0.5, 0.5)))
                else:
                        tp = t0 + min(1500, lat(90, 0.9))
                        if tp < end:
                                pay = (tp, True)
                                tpaid = tp + lat(0.5, 0.5)
                                trans.append(("created", "paid", tpaid))
                                if R.random() < 0.015:
                                        tc = tpaid + R.uniform(600, 6 * 3600)
                                        if tc < end:
                                                trans.append(("paid", "cancelled", tc))
                                                cancel_reason = "customer_request"
                                else:
                                        fresh = PARENT[products[lines[0][0]][1]] == "fresh"
                                        tship = tpaid + (R.uniform(1, 6) if fresh else R.uniform(2, 36)) * 3600
                                        if tship < end:
                                                trans.append(("paid", "shipped", tship))
                                                tdone = tship + R.uniform(1, 6) * 86400
                                                if tdone < end:
                                                        trans.append(("shipped", "completed", tdone))
                status = trans[-1][1]
                status_count[status] = status_count.get(status, 0) + 1
                cancelled = status == "cancelled"
                updated = trans[-1][2]
                idem = f"{R.getrandbits(128):032x}" if R.random() < 0.7 else None
                t_ord.add(
                        oid,
                        cid,
                        status,
                        subtotal,
                        disc,
                        total,
                        "CNY",
                        "f",
                        idem,
                        point(clon, clat),
                        ts(t0),
                        ts(updated),
                )
                items_payload = []
                for pi, q in lines:
                        p = products[pi]
                        t_item.add(g.uuid7(t0), oid, p[0], q, p[2])
                        items_payload.append({"product_id": p[0], "quantity": q, "unit_price_cents": p[2]})
                        # 预占：顾客最近的有货仓
                        wi = next(j for j in wo if j in stocked[pi])
                        w = wh[wi]
                        dist = haversine_m(clon, clat, w[2], w[3])
                        rs = "released" if cancelled else "confirmed"
                        rupd = trans[-1][2] if cancelled else t0 + lat(0.3, 0.6)
                        t_res.add(g.uuid7(t0), oid, p[0], w[0], q, rs, f"{dist:.1f}", ts(t0 + 900), ts(t0), ts(rupd))
                        if not cancelled:
                                reserved[(pi, wi)] = reserved.get((pi, wi), 0) + q
                        sold_units[pi] += q
                        wh_units[(pi, wi)] = wh_units.get((pi, wi), 0) + q
                for frm, to, tt in trans:
                        t_hist.add(g.uuid7(tt), oid, frm if frm else None, to, ts(tt), "order_svc")
                order_event(
                        t0,
                        oid,
                        "order.created",
                        {
                                "order_id": oid,
                                "customer_id": cid,
                                "items": items_payload,
                                "subtotal_cents": subtotal,
                                "discount_cents": disc,
                                "total_cents": total,
                                "pricing_degraded": False,
                        },
                        total,
                )
                pay_id = None
                if pay:
                        tp, ok = pay
                        pay_id = g.uuid7(tp)
                        txn = f"MP{R.randrange(10**14):014d}"
                        st = "succeeded" if ok else "failed"
                        t_pay.add(
                                pay_id,
                                oid,
                                total,
                                st,
                                "mockpay",
                                txn,
                                jdump({"order_id": oid, "status": st, "amount_cents": total, "provider_txn_id": txn}),
                                ts(tp),
                        )
                        pev = g.uuid7(tp)
                        ppub = tp + lat(0.15, 0.6)
                        t_pob.add(
                                pev,
                                "payment",
                                pay_id,
                                "payment." + st,
                                jdump(
                                        {
                                                "payment_id": pay_id,
                                                "order_id": oid,
                                                "amount_cents": total,
                                                "provider_txn_id": txn,
                                        }
                                ),
                                jdump(trace()),
                                "published",
                                0,
                                ts(tp),
                                None,
                                ts(tp),
                                ts(ppub),
                        )
                        t_ord_in.add(pev, "payment." + st, ts(ppub + lat(0.05, 0.8)))
                for frm, to, tt in trans[1:]:
                        if to in ("paid", "cancelled"):
                                body = {"order_id": oid, "customer_id": cid, "total_cents": total}
                                if pay_id and frm == "created":
                                        body["payment_id"] = pay_id
                                if to == "cancelled" and cancel_reason:
                                        body["reason"] = cancel_reason
                                order_event(tt, oid, "order." + to, body, total)
                if n % 100_000 == 0 and n:
                        log(f"orders: {n}")
        log(f"orders: {n_ord} status={status_count}")

        # ---- 库存：on_hand = 已确认预占 + 可售（按日均销量 × 30~120 天覆盖；爆款 ×3 安全库存；长尾 6% 缺货）----
        t_stock = table(
                "inventory_svc.stock", ["id", "product_id", "warehouse_id", "on_hand", "reserved", "updated_at"]
        )
        days_n = span / 86400
        for pi in range(n_prod):
                hot = ranks[pi] / n_prod <= 0.01
                k = len(stocked[pi])
                for wi in sorted(stocked[pi]):
                        res = reserved.get((pi, wi), 0)
                        daily_units = (wh_units.get((pi, wi), 0) or sold_units[pi] / k) / days_n
                        avail = math.ceil(daily_units * R.uniform(30, 120)) + R.randint(5, 60)
                        if hot:
                                avail *= 3
                        elif R.random() < 0.06:
                                avail = 0
                        t0 = start - R.uniform(1, 200) * 86400
                        t_stock.add(
                                g.uuid7(t0), products[pi][0], wh[wi][0], res + avail, res, ts(end - R.uniform(0, 86400))
                        )
        log("stock done")

        # ---- 后台任务历史（与线上节奏一致）----
        t_jobs = table("ops.jobs", ["id", "job_name", "status", "started_at", "finished_at", "affected", "detail"])
        t = start
        while t < end:
                st = t + R.uniform(0, 0.05)
                t_jobs.add(
                        g.uuid7(st), "inventory.release_expired", "succeeded", ts(st), ts(st + lat(0.004, 0.5)), 0, None
                )
                if int(t) % 60 < 30:
                        moved = archive_by_min.get(int(t // 60), 0)
                        st2 = st + 0.1
                        t_jobs.add(
                                g.uuid7(st2),
                                "order.archive_outbox",
                                "succeeded",
                                ts(st2),
                                ts(st2 + lat(0.01 + moved * 0.0002, 0.5)),
                                moved,
                                None,
                        )
                t += 30

        t_daily = table(
                "analytics_svc.order_events_daily", ["day", "event_type", "events", "amount_cents", "updated_at"]
        )
        for (day, et), (cnt, amt) in sorted(daily.items()):
                t_daily.add(day, et, cnt, amt, ts(end))

        for tb in T.values():
                tb.close()
        months_back = (ld.year - y) * 12 + (ld.month - m) + 1
        manifest = {
                "scale": a.scale,
                "seed": a.seed,
                "start": ts(start),
                "end": ts(end),
                "months_back": months_back,
                "tables": {n: {"columns": tb.cols, "rows": tb.rows} for n, tb in T.items()},
                "status_count": status_count,
                "generated_seconds": round(time.time() - t_begin, 1),
        }
        with open(os.path.join(a.out, "manifest.json"), "w", encoding="utf-8") as f:
                json.dump(manifest, f, ensure_ascii=False, indent=1)
        log(f"done: {sum(tb.rows for tb in T.values()):,} rows")


if __name__ == "__main__":
        main()
