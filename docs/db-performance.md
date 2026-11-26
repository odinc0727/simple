# 数据库性能排查：没走索引 / 有损耗的查询（2026-11-26）

本文记录一次“用证据找慢查询”的完整过程：开启观测 → 真实负载 → 取证 → 只修有证据的问题 → 前后对比 → 回归。
所有时间为 UTC+8；数字来自 compose 栈（Patroni PG 19 ×3 + HAProxy），负载为 k6 `order.js` 300/s × 120s +
`graphql.js` 100/s × 120s，外加每秒轮询运维视图（taskStatus、/debug/outbox、订单时间线、myOrders）的脚本。
K8S（CNPG）只同步了配置，**未在 kind 上复测**（kind 集群已删除）。

## 1. 观测手段（已常驻开启）

| 组件 | 作用 | compose（Patroni） | K8S（CNPG） |
|---|---|---|---|
| [pg_stat_statements](https://www.postgresql.org/docs/19/pgstatstatements.html) | 每条语句的次数、平均/最大耗时、buffer | `shared_preload_libraries`，`track=all`（含函数内部语句） | Operator 默认已预加载 |
| [auto_explain](https://www.postgresql.org/docs/19/auto-explain.html) | 超过阈值的语句把实际执行计划写进日志 | `log_min_duration=200ms`、`sample_rate=0.1`、`log_analyze/log_buffers=on`、`log_timing=off`、`log_nested_statements=on` | 设置 `auto_explain.*` 参数即由 Operator 自动加入预加载 |
| [track_io_timing](https://www.postgresql.org/docs/19/runtime-config-statistics.html#GUC-TRACK-IO-TIMING) | 计划与统计中区分 I/O 时间 | `on` | `on` |

配置位置：`docker/patroni/patroni.yml`（新集群 bootstrap 用）、`docker/postgres/Dockerfile`（单机镜像 CMD）、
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

## 2. 修复的问题（前后对比）

“前”= 基线压测（未改动），“后”= 修复后三轮回归（r2–r4，同样负载）或同一时刻的 A/B，具体见各行说明。

| # | 位置 | 证据（前） | 原因 | 修复 | 后 |
|---|---|---|---|---|---|
| 1 | `inventory_svc.release_expired_reservations`（迁移 0018） | 9.78 ms、3,047 buffer/次；held 部分索引在一轮压测中被扫 971 次、读 938,630 个索引项 | `expires_at < clock_timestamp()`：VOLATILE 函数不能做索引条件，只能扫完整个部分索引逐行过滤（含大量未清理的死项）；同时 confirm 的 `WHERE order_id=$1 AND status='held'` 在某些统计下也会误选这条部分索引（排查中 20s 窗口内 123 buffer/次） | 改用 STABLE 的 `now()`；部分索引谓词加恒真的 `quantity > 0`（CHECK 保证），让按 order_id 的查询推不出该谓词、回到唯一索引 | 2.73 ms、31.8 buffer/次；三轮回归该索引 16 次扫描、0 个索引项（只剩定时任务），确认语句 0.47 ms / 22.2 buffer，全部走 `(order_id, product_id)` 唯一索引 |
| 2 | 种子表统计信息（0018） | `catalog.products`、`inventory_svc.warehouses` 等 `reltuples=-1`（从未 ANALYZE），products 估 205 行（实 5 行） | 行数低于 autovacuum 分析阈值（50 + 10%），永远不会自动分析 | 迁移末尾 `ANALYZE` 种子表 | reserve_stock 中选库存语句 21.9 → 9.3 buffer/次；reserve_stock 整体 130.7 → 65.8 buffer/次、6.99 → 6.02 ms |
| 3 | `ops.v_outbox_status`（0020，taskStatus / 运维轮询） | 27.2 ms、3,549 buffer/次（顺序扫描 outbox 全表 4.3 万行，且随表增长线性变慢） | 对全表 `GROUP BY status` 求精确条数与 max(attempts) | pending / dead 走部分索引精确计数；published 用 `ops.estimated_rows()`（reltuples/relpages × 当前页数）估算并标 `is_estimate`；oldest 用主键顺序；新增 `payment_outbox_dead_idx` 等 | 1.47–1.66 ms、190–226 buffer/次 |
| 4 | `ops.v_inbox_status`（0020） | 旧视图对 3 张 inbox 全表顺序扫描 + GROUP BY；同一负载下 A/B（r3 中交替执行 20 次）：中位 53.6 ms | 同上，代价与表总行数成正比 | SECURITY DEFINER 函数 `ops.inbox_status()`：松散索引扫描取事件类型；常见类型 total 取 MCV 频率 × 估算行数；稀有类型、近 5 分钟、最后到达时间用带字面量的动态 SQL 走 `(event_type, received_at)` 索引 | A/B 中位 13.5 ms（buffer 反而更多：2,308 → 7,642，来自 5 分钟窗口内的可见性回表，均为内存命中）；空闲时 19.7 ms → 2.7 ms |
| 5 | `ops.v_job_latest`（0020） | 20 万行合成数据：30.9 ms、10,007 buffer | `DISTINCT ON` 需要排序全表 | 递归 CTE 松散扫描 + `LATERAL` 每个任务取最新一条 | 合成数据 0.07 ms、26 buffer；压测中 0.11–0.37 ms |
| 6 | BFF `myOrders`（代码） | 同一客户（7 单）A/B：0.25 ms、43 buffer；20 单客户 2.27 ms、108 buffer | `v_order_summary` 先 GROUP BY 该客户全部订单再排序取前 N，随历史订单数线性增长 | 直接按 `(customer_id, created_at DESC)` 索引取前 N，再 `LATERAL` 汇总件数 | 7 单 0.06 ms、37 buffer；20 单 0.056 ms、27 buffer |
| 7 | `order_svc.order_timeline`（0019） | 扫描所有月分区的历史表 | 只按 order_id 查，无法裁剪分区 | 增加 `changed_at >= 订单创建时间 - 1 天`（InitPlan 参数 → 运行时分区裁剪） | 旧分区显示 never executed；buffer 16 → 14（分区越多收益越大；未来分区与 default 仍会扫） |
| 8 | `place_order` 限购计数（0019） | `created_at > clock_timestamp() - …` 只能做 Filter（Rows Removed by Filter: 8） | VOLATILE 函数 | 改用 `now()` | 两列都进入 Index Cond，2 buffer |
| 9 | `catalog.similar_products`（0021） | 5 万合成商品：Seq Scan + Sort 17.1 ms、915 buffer；HNSW 带过滤时只返回 5/20 行 | 查询向量来自 JOIN（不是参数），HNSW 无法使用；过滤后结果不足 | plpgsql：先取出源向量再 `ORDER BY embedding <=> v LIMIT k`，函数级 `SET hnsw.iterative_scan = strict_order` | 合成数据 ~0.7 ms、20/20 行；真实 5 个商品时规划器仍正确选择顺序扫描（0.15 ms，2 buffer/次） |

## 3. 删除的索引

| 索引 | 证据 | 理由 |
|---|---|---|
| `order_svc.orders_status_created_idx`（0022） | 基线一轮压测 `idx_scan = 0`，同期 37,118 次插入都要维护它（1.2 MB）；代码、脚本、runbook 中无按 orders.status 过滤 / 排序的查询 | 纯写入成本。注意：曾预期删除后状态 UPDATE 能走 HOT，实测（事务内 2,000 行 created→paid 后回滚）有无此索引 `n_tup_hot_upd` 都是 0——orders 页面是满的（fillfactor 100），所以不声称 HOT 收益 |

## 4. 检查过但保持不变

| 项 | 结论 |
|---|---|
| `order_svc.outbox` 的 `outbox_aggregate_idx`（服务未用） | `scripts/smoke.sh`、`scripts/ha-drill.py`、`db/tests/feature_check.sql` 与 runbook 按 aggregate_id 查询，保留 |
| `notification_svc.notifications_customer_created_idx` | 支撑外键 / 按客户查询，保留 |
| `reservations_pkey` 等主键 idx_scan=0 | 主键约束本身需要，保留 |
| 外键列无索引：`stock.warehouse_id`、`reservations(product_id, warehouse_id)` | stock 只有 15 行，且库存键不变、不删行，引用方不会触发反查 |
| 小表顺序扫描（warehouses、products、stock、ops.jobs、payment_svc.outbox、order_svc.inbox） | 只有几行到几百行，顺序扫描是规划器的正确选择 |
| outbox relay 的 `clock_timestamp()` | pending 集合很小，部分索引内逐行过滤代价可忽略 |
| outbox 更新不能 HOT | 状态列在部分索引谓词中，必然非 HOT；批量 UPDATE 784–800 buffer/批（约 70 行/批），可接受 |
| `reserve_stock` 的高耗时 | 主要是行锁竞争与 `pg_sleep` 退避，不是索引问题 |
| `v_inbox_status` 在“表内几乎全是近 5 分钟数据”时走顺序扫描 | 规划器正确：计数覆盖整表时顺序扫描比回表便宜（新建环境压测 r5：14.3 ms、630 buffer/次） |
| 物化视图、触发器、PostGIS KNN | `report.mv_daily_sales` 由定时任务刷新，不在请求路径；状态历史触发器每单一条 INSERT（0.12 ms、3.6 buffer）；`<->` 排序的仓库只有 3 行，规划器顺序扫描（选库存语句 0.44 ms、9.3 buffer），GiST 索引在仓库变多时才会被用上 |

## 5. 回归（修复后，300/s × 120s）

| 轮次 | order.js 失败 | p95 / p99 | graphql.js 失败 | 对账（订单 / outbox / Kafka / 3 个 inbox / 预占 / 库存 / 重复通知） | Kafka lag |
|---|---|---|---|---|---|
| r2 | 0 / 71,824 | 102 / 323 ms | 0 / 12,000 | 37,169 单，全部 0 差异 | 0 |
| r3 | 0 / 71,902 | 60 / 223 ms | 0 / 12,001 | 37,128 单，全部 0 差异 | 0 |
| r4 | 0 / 71,982 | 46 / 91 ms | 0 / 12,001 | 37,228 单，全部 0 差异 | 0 |
| r5（`compose-smoke --fresh` 之后的新环境） | 0 / 71,904 | 98 / 240 ms | 0 / 12,001 | 37,209 单，全部 0 差异 | 0 |

基线（修复前）同负载：p95 131 ms、p99 308 ms、0 失败。k6 阈值未放宽，也没有加客户端重试。

## 6. 教训

- `clock_timestamp()`、`random()` 等 VOLATILE 函数出现在 WHERE 里就不能当索引条件；事务内语义允许时用 `now()`。
- 两条谓词相同的部分索引会互相“抢”计划；`IS NOT NULL` 用在 NOT NULL 列上会被规划器消掉，不能用来区分。
- 关联子查询里 `col = 外层值` 是参数，规划器按 1/n_distinct 估算；需要按值区分时用带字面量的动态 SQL。
- pgvector 的 HNSW 只在 `ORDER BY 列 <=> 常量/参数 LIMIT k` 时可用；带过滤时开 `hnsw.iterative_scan`。
- 在线上索引上做合成数据实验（即使回滚）会让 HNSW 索引膨胀，结束后要 `VACUUM` + `REINDEX`。
