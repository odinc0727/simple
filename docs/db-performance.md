# 数据库性能排查：没走索引 / 有损耗的查询（2026-11-26，真实规模数据集复验）

本文记录“用证据找慢查询”的过程：开启观测 → 真实规模数据 + 真实负载 → 取证 → 只修有证据的问题 → 前后对比 → 回归。
**本版所有数字都来自 medium 真实规模数据集**（见第 2 节；不是几十行的种子，也不是临时插入的合成行）。
时间为 UTC+8；环境为 compose 栈（Patroni PG 19 ×3 + HAProxy，`shared_buffers` 128MB，PG 容器 `mem_limit` 1GiB）。
负载：k6 `order.js` 300/s × 120s + `graphql.js` 100/s × 120s（按数据集热度抽商品 / 客户，见第 2.3 节）+ 每秒轮询运维视图的脚本。
K8S（CNPG）只同步了配置与加载路径，**未在 kind 上复测**（kind 集群已删除）。

## 1. 观测手段（已常驻开启）

| 组件 | 作用 | compose（Patroni） | K8S（CNPG） |
|---|---|---|---|
| [pg_stat_statements](https://www.postgresql.org/docs/19/pgstatstatements.html) | 每条语句的次数、平均/最大耗时、buffer | `shared_preload_libraries`，`track=all`（含函数内部语句） | Operator 默认已预加载 |
| [auto_explain](https://www.postgresql.org/docs/19/auto-explain.html) | 超过阈值的语句把实际执行计划写进日志 | `log_min_duration=200ms`、`sample_rate=0.1`、`log_analyze/log_buffers=on`、`log_timing=off`、`log_nested_statements=on` | 设置 `auto_explain.*` 参数即由 Operator 自动加入预加载 |
| [track_io_timing](https://www.postgresql.org/docs/19/runtime-config-statistics.html#GUC-TRACK-IO-TIMING) | 计划与统计中区分 I/O 时间 | `on` | `on` |

配置位置：`platform/db/images/patroni/patroni.yml`（新集群 bootstrap 用）、`platform/db/images/postgres/Dockerfile`（单机镜像 CMD）、
`deploy/k8s/base/infra/postgres-cluster.yaml`。已运行的 Patroni 集群需 `patronictl edit-config` 后滚动重启
（`shared_preload_libraries` 只能重启生效）。

排查时临时把 auto_explain 调到 50ms / 全采样，结束后回到 200ms / 10%。常用取证 SQL：

```sql
SELECT pg_stat_statements_reset(); SELECT pg_stat_reset();          -- 压测前清零
SELECT calls, mean_exec_time, (shared_blks_hit+shared_blks_read)/calls AS blks_per_call, query
  FROM pg_stat_statements ORDER BY total_exec_time DESC LIMIT 30;    -- Top N
SELECT schemaname, relname, seq_scan, seq_tup_read, idx_scan
  FROM pg_stat_user_tables ORDER BY seq_tup_read DESC;               -- 顺序扫描大户
SELECT schemaname, relname, indexrelname, idx_scan, pg_size_pretty(pg_relation_size(indexrelid))
  FROM pg_stat_user_indexes ORDER BY idx_scan;                       -- 从未使用的索引
```

函数 / 视图内部语句再逐条 `EXPLAIN (ANALYZE, BUFFERS)`（带 `SET LOCAL ROLE` 与 `app.customer_id`，与线上 RLS 一致）。

## 2. 数据集（e2e/seed，可复现）

### 2.1 定义

`e2e/seed/gen_dataset.py`（只用 Python 标准库）按固定种子 `20261126` 生成，同一 `--scale` + `--end` 输出逐字节相同
（`e2e/seed/test_seed_gen.py` 校验）。生成文件不入库，只提交生成器。

| 规模 | SKU | 客户 | 历史订单 | 历史月数 | 说明 |
|---|---|---|---|---|---|
| small | 2,000 | 20,000 | 30,000 | 2 | 单元测试用，生成约 6 s |
| **medium**（默认） | 20,000 | 200,000 | 600,000 | 6 | 本文所有数字；生成 90 s、13,421,118 行、2.5 GB |
| large | 100,000 | 1,000,000 | 5,000,000 | 12 | **未实测** |

生成规则（细节见 `e2e/seed/gen_dataset.py` 与 `e2e/seed/catalog_data.py` 注释）：

- 类目：8 个一级（数码 / 服饰 / 生鲜 / 家居 / 美妆个护 / 食品饮料 / 母婴 / 图书）、41 个叶子（迁移 0023 `catalog.categories`）；
  中文品名 = 虚构品牌 + 系列 + 商品主体词 + 规格；价格按叶子类目的对数正态分布并取“心理价位”（如 ¥349、¥29.9）。
- 热度：Zipf(0.8) × 叶子权重；向量 = 一级类目中心 + 叶子偏移 + 商品主体偏移 + 品牌偏移 + 噪声（8 维），相似推荐能聚到同类。
- 仓库：24 个真实城市坐标（含 0008 的 SH/BJ/SZ 固定仓）；客户按 36 个城市人口加权落点；库存 = 已预占 + 30–120 天日销，热卖 ×3，长尾 6% 缺货。
- 订单：日内曲线（晚高峰）、大促日历（618、双 11、双 12、年货节）；状态流转：约 4% 超时取消、5% 支付失败、1.5% 支付后取消，
  其余 paid → shipped → completed；每单完整的状态历史、outbox（1 天前的已归档到 `ops.outbox_archive`，0027 起为 `order_svc.outbox_archive`）、支付与支付 outbox、
  各服务 inbox、通知、分析日汇总、预占；`ops.jobs` 按 30 s / 60 s 节奏的历史运行记录。
- UUIDv7 的时间戳与历史 `created_at` 一致（RFC 9562 §5.7）；姓名由常见姓氏 + 名字随机组合，邮箱为 `user0000001@mail.example.org`
  （保留域名 example.org，明显虚构但格式真实）；客户表没有手机号列，数据集不含任何真实个人信息。0008 的固定种子（e2e / smoke 依赖）不改动，生成的 SKU 为 `SKU1000xxxx`，排在种子之后。

### 2.2 medium 实际分布（加载后统计）

| 项 | 值 |
|---|---|
| 行数 | 商品 20,000（在售 19,005）、客户 200,000（下过单 146,160）、订单 600,000、订单行 1,056,000、状态历史 200 万+、outbox 归档约 100 万、通知 121 万、任务记录 90.6 万、库存行 88,302 |
| 订单状态 | completed 87.76%、cancelled 10.38%、shipped 1.58%、paid 0.28% |
| 客户集中度 | 单客户最多 177 单，中位 2 单；前 20% 客户贡献 55.3% 订单 |
| 商品集中度 | Top 1 商品占 4.61% 销量；Top 1% SKU 占 35.9% |
| 大促 | 平日约 2,900 单/天；6/18 7,694 单；11/11 15,973 单（0 点一小时 2,058 单） |
| 价格中位数 | 数码 ¥349、生鲜 ¥30.9 |
| 推荐质量 | 相似商品 Top 5 100% 同叶子类目 |
| 时间窗 | 2026-05-01 00:00 至 2026-11-26 19:00（UTC+8）；状态历史按月分区，default 分区 0 行 |

### 2.3 生成与加载

```bash
e2e/seed/seed-load.sh                       # 默认 --scale medium --target compose；--end 缺省取当前整点
e2e/seed/seed-restock.sh                    # 多轮 300/s 压测前“大促备货”，并重新导出 e2e/loadtest/data/hot.json
```

`seed-load.sh`：生成 → 建历史月分区 → 4 路并行 COPY（`session_replication_role=replica` 跳过触发器 / 外键）→
`e2e/seed/sql/verify.sql` 全量校验（外键、跨服务引用、预占合计 = reserved、状态 = 最后一条历史、UUIDv7 = created_at 等 20 项，任一非 0 即失败）
→ `VACUUM (ANALYZE)` → 刷新 `report.mv_daily_sales` → 导出 k6 样本 `e2e/loadtest/data/hot.json`。实测（medium）：

| 阶段 | 首次（含生成） | `compose-smoke --fresh` 后重载（复用生成文件） |
|---|---|---|
| 生成 | 90 s | 0 s |
| COPY | 56 s | 62 s |
| 校验 | 10 s | 8 s |
| VACUUM ANALYZE + 物化视图 | 21 s | 21 s |
| 合计 | 180 s | 94 s |

加载后数据库 3.6 GB。为什么需要 `seed-restock.sh`：数据集按日常销量备货，而 300/s × 120s 一轮约 3.7 万单 ≈ 日常 12 天；
连续第 5 轮（r4）时热卖 SKU 售罄，下单 409 `insufficient stock` 479 次（业务上正确，但压测就变成了测缺货）。
补货只把热卖前 3000 的库存行可售量补到 ≥ 5000（只改 on_hand，不动预占，对账不受影响），记录到 `ops.jobs`（`inventory.restock`）。

## 3. 上一轮 9 处修复在真实数据下复验

方法：同一份数据、同一时刻，旧写法（临时视图 / 临时函数 / 事务内重建旧索引后回滚）与现行写法交替执行
`EXPLAIN (ANALYZE, BUFFERS)` 15 次取中位数（`perf/ab_real.py`，空闲时）；“压测中”列取自最终回归 r10 的 pg_stat_statements。
客户样本按订单数分位选取（压测轮次会给热门客户追加订单，所以订单数比加载时多）。

| # | 位置 | 旧写法（真实数据） | 现行写法（真实数据） | 压测中（r10） |
|---|---|---|---|---|
| 1 | 预占确认 / 过期扫描（0018） | 事务内重建旧索引 `(expires_at) WHERE status='held'`：确认语句的通用计划与定制计划**都**选它，`order_id` 只能做 Filter（在 109 万 confirmed 行的真实统计下问题依旧） | 两种计划都走 `(order_id, product_id)` 唯一索引，`order_id` 为 Index Cond | 确认语句 37,017 次 0.64 ms、26.1 buffer/次 |
| 2 | 种子表 ANALYZE（0018） | 不适用：加载流程本身做 `VACUUM (ANALYZE)` | — | — |
| 3 | `ops.v_outbox_status`（0020） | 382.58 ms、59,417 buffer（顺序扫描 order outbox + 57.5 万行的 payment outbox） | 2.09 ms、489 buffer | 0.99 ms、166 buffer |
| 4 | `ops.v_inbox_status`（0020） | 315.99 ms、25,935 buffer | 51.24 ms、6,892 buffer | 38.08 ms、6,571 buffer（见第 5 节） |
| 5 | `ops.v_job_latest`（0020，ops.jobs 90 万行） | 646.70 ms、34,572 buffer | 0.21 ms、35 buffer | 0.32 ms、36 buffer |
| 6 | BFF `myOrders`（代码） | 3 单 0.51 ms / 24；12 单 1.25 ms / 63；37 单 2.93 ms / 191；274 单 20.76 ms / 1,380 buffer | 0.10–0.14 ms，18–54 buffer，与历史订单数无关 | 6.35 ms、44.6 buffer（I/O 为主，见第 5 节） |
| 7 | `order_timeline` 分区裁剪（0019） | 0.74 ms、28 buffer（探测全部 10 个月分区的索引） | 0.16 ms、32 buffer（多一次订单主键查找，换来只访问 1–2 个分区） | 1.57 ms、14.6 buffer |
| 8 | 限购计数 `now()`（0019） | 0.06 ms、16 buffer（`clock_timestamp()` 只能做 Filter） | 0.02 ms、4 buffer | — |
| 9 | `similar_products` HNSW（0021，2 万商品） | 8.10 ms、443 buffer（JOIN 取向量 → 顺序扫描全表 + 排序） | 6.10 ms、288 buffer（EXPLAIN 计时含函数开销） | 1,817 次 1.30 ms、224.1 buffer |

第 9 项在 2 万商品时差距不大（整表只有约 440 个页），收益随商品数线性增长；结果正确性（带过滤仍返回满 k 行）是这次修复的主要理由。

## 4. 数据变大后新暴露的问题（已修复）

“前”= 修复前基线轮 b0（同一数据集、同样负载），“后”= 最终回归 r10，除非另有说明。

| # | 位置 | 证据（前） | 原因 | 修复 | 后 |
|---|---|---|---|---|---|
| A | 商品搜索 `searchProducts`（0024 + BFF） | 2,385 次、22.78 ms、508 buffer/次，合计 54 s；`catalog.products` 一轮被顺序扫描 1,239 次、读 2,480 万行；k6 search p95 92 ms | `name ILIKE '%词%'` 没有可用索引；命中少的词要扫完整表。pg_trgm 只能索引 ≥ 3 字的词，k6 词表 307 个里 150 个是 2 字中文词（手机、鼠标）——事务内试建 trigram 索引：3 字以上 6.54 → 1.11 ms，2 字 5.75 → 5.74 ms | 内置功能实现二元组索引：`catalog.name_bigrams(name)`（相邻 2 字符集合）上建 GIN，查询先 `@>` 预筛再 ILIKE 复核；1 字关键词保持原写法 | 307 个词逐个：平均 6.16 → 0.19 ms，最慢 15.16 → 0.80 ms；压测中 2,407 次 1.80 ms、189.4 buffer（含库存子查询）；products 顺序扫描 0 次；k6 search p95 18.3 ms |
| B | 商品可售库存子查询（0025 + BFF） | 每页 20 个商品的库存子查询约 230 buffer（列表 249 / 搜索 508 buffer/次中的大头） | 经 `ops.v_stock_levels` 按 sku 再关联 products、warehouses，汇总可售量用不到这两张表 | `ops.v_product_available`（按 product_id 分组，条件下推到 stock 唯一索引；0027/0028 起由 inventory 的 `GetAvailability` gRPC 用同样的写法提供，视图已删除） | 同一批 8 个类目首页：232 → 100 buffer、0.272 → 0.147 ms；2 万个商品两种写法结果 0 差异 |
| C | 类目列表页（0024 + BFF） | 1,507 次（缓存未命中）2.05 ms、249 buffer/次；最小叶子 furniture 首页沿 sku 索引过滤掉 1,719 行 | 只有 sku 索引，稀疏类目要边走边过滤 | `(category, sku) WHERE active` 索引；叶子类目用等值条件（`= ANY(数组)` 不会用它做有序扫描）；删掉从未使用的 `(category, price_cents)` | 叶子页 0.80 ms、103.6 buffer；一级类目页 0.51 ms、91.6 buffer（A、B、C 合计效果） |
| D | BFF `customers`（代码） | 返回 149,361 行、6.9 MB、0.3–0.4 s | `id <= 种子上界` 把所有更早注册的客户都算进来（UUIDv7 按时间递增） | 两端都限定为 0008 种子范围 | 2 行、0.035 s |
| E | BFF `products` 一次返回全部（代码 + schema） | 19,005 行；带相似推荐时 2.33–6.66 s（1.9 万次推荐调用） | 无分页 | 按 sku 键集分页（默认 20、最多 50）+ Redis 读缓存 | 20 行、0.065 s；k6 products p95 10.75 ms |
| F | `e2e/reconcile.sh`（对账脚本） | 关联子查询版库存核对 120 s 仍未完成；排空检查 `status <> 'published'` 每次顺序扫描 57.5 万行 payment outbox；订单按 created_at 过滤每次顺序扫描 orders 3 次 | 关联子查询；`<>` 用不上部分索引；orders 没有 created_at 索引 | 集合式核对；排空检查只数 pending / dead（命中部分索引）；用 UUIDv7 主键下界（since 前 5 分钟）+ created_at 双条件 | 整个对账 1.7 s；orders 顺序扫描 0 次 |

## 5. 检查过但保持不变

| 项 | 结论（真实数据） |
|---|---|
| `myOrders` 压测中 6–7 ms | 每次约 15 个块要从磁盘读（读耗时约 6 ms/次）。查询本身已走 `(customer_id, created_at DESC)` 索引、与历史单数无关（第 3 节）；慢在 PG 容器 `mem_limit` 1GiB（页缓存计入 cgroup）而数据库 3.6 GB、订单 + 订单行约 430 MB。属于资源配置，不是索引问题；生产按内存调 `shared_buffers` / 容器内存，本仓库未改 |
| `v_inbox_status` 压测中 38 ms | 旧视图随表总行数增长（3 个 inbox 合计数百万行，316 ms）已修复；剩下的是“近 5 分钟”精确计数，300/s 时每个 inbox 5 分钟内约 9 万行，代价随事件速率而非历史量增长。轮询间隔内可接受 |
| 归档 `archive_published_outbox_v2` | 已走 `outbox_published_at_idx`（0017），压测中 3.5 ms / 163 buffer/次 |
| 物化视图 `report.mv_daily_sales` 刷新 | 60 万订单全量 `REFRESH ... CONCURRENTLY` 2.45 s；没有定时任务调用，不在请求路径，不阻塞读 |
| 最近仓库（PostGIS KNN） | 24 个仓，`inventory_svc.warehouses` 每次预占顺序扫描 24 行（规划器正确选择）；reserve_stock 整体 3–4 ms，主要是行锁 |
| 过期预占部分索引的死项 | 0 个 held 行时索引 3.2 MB、空扫描 202 buffer（每 30 s 一次）；autovacuum 清理后消失，未调参数 |
| 未使用的索引（r7 统计） | `notifications_customer_created_idx` 77 MB、`payments_order_idx` 22 MB、`order_items_product_idx` 16 MB：分别支撑按客户查通知、按订单查支付（smoke / runbook）、`products` 外键 ON DELETE RESTRICT 的反查，保留 |
| `payment_svc.outbox` 没有归档 | 57.5 万行持续增长；现有查询都走部分索引不受影响，归档策略未实现（记为待办） |
| 0022 删除 `orders_status_created_idx` | 真实数据下仍无按 orders.status 过滤 / 排序的语句（pg_stat_statements 中未出现）；未再做写入对比 |

## 6. 回归（全部修复后，300/s × 120s）

最终三轮在 `compose-smoke --fresh` → `seed-load.sh` 重载 medium → `seed-restock.sh` 之后连续执行（r8 为重载后的冷缓存）：

| 轮次 | order.js 失败 | p95 / p99 | graphql.js 失败 | k6 读路径 p95（search / products / product / myOrders） | 对账（订单数，全部差异项） | Kafka lag |
|---|---|---|---|---|---|---|
| r8 | 0 / 71,628 | 226.75 / 387.99 ms | 0 / 14,626 | 43.94 / 26.13 / 50.38 / 79.41 ms | 37,038 单，全部 0 | 0 |
| r9 | 0 / 71,872 | 117.31 / 199.82 ms | 0 / 14,753 | 24.85 / 14.58 / 29.42 / 46.04 ms | 37,161 单，全部 0 | 0 |
| r10 | 0 / 71,980 | 71.95 / 117.94 ms | 0 / 14,659 | 18.30 / 10.75 / 19.13 / 34.96 ms | 37,196 单，全部 0 | 0 |

修复前基线 b0（同数据、同负载）：order.js 0 / 71,702，p95 141.79 ms、p99 280.51 ms；search p95 92 ms、products 22.24 ms、product 40.99 ms、myOrders 60.67 ms。
k6 阈值未放宽，没有加客户端重试。另：重载前的 r5–r7（补货后、全部修复）也是 0 失败、对账全 0、lag 0。

## 7. 教训
- `clock_timestamp()`、`random()` 等 VOLATILE 函数出现在 WHERE 里就不能当索引条件；事务内语义允许时用 `now()`。
- 两条谓词相同的部分索引会互相“抢”计划；`IS NOT NULL` 用在 NOT NULL 列上会被规划器消掉，不能用来区分。
- 关联子查询里 `col = 外层值` 是参数，规划器按 1/n_distinct 估算；需要按值区分时用带字面量的动态 SQL。
- pgvector 的 HNSW 只在 `ORDER BY 列 <=> 常量/参数 LIMIT k` 时可用；带过滤时开 `hnsw.iterative_scan`。
- 在线上索引上做合成数据实验（即使回滚）会让 HNSW 索引膨胀，结束后要 `VACUUM` + `REINDEX`。
- 中文子串搜索不能指望 pg_trgm：2 字词抽不出三元组；相邻二元组数组 + GIN（`@>`）+ ILIKE 复核即可，无需额外扩展。
- 数据量小的时候“全量返回 / 无分页 / 关联子查询对账”都看不出问题，必须在接近真实规模的数据上取证。
- 压测数据也要符合业务：库存会被卖完，多轮压测前要像大促一样备货，否则测的是缺货路径。
