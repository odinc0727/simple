-- =============================================================================
-- 基线迁移 0020.4（冻结，勿改）：拆分自旧的 db/migrations/0020_ops_views_index_driven.sql
-- 归属：platform。内容：运维视图改为走索引（estimated_rows / inbox_status）
-- 全新库：迁移执行器按全局版本序（0020.1、0020.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
-- =============================================================================
-- 0020 运维视图改为走索引：v_outbox_status / v_inbox_status / v_job_latest
-- =============================================================================
-- 这三个视图是“任务状态可观测”的数据源：Web 运维面板每 3 秒轮询一次 GraphQL taskStatus（每个打开的标签页一份），
-- order 服务的 GET /debug/outbox 也读它们。原定义全部是 “整表 GROUP BY / DISTINCT ON”，耗时与表行数线性相关，
-- 而 outbox 保留 1 天、inbox 不清理，行数只增不减。
--
-- 证据（2026-11-26 UTC+8，compose 栈，k6 order.js 300/s × 120s 之后，约 4.3 万订单；详见 docs/db-performance.md）：
--   v_outbox_status：Seq Scan on order_svc.outbox 43,007 行 + HashAggregate，31.5 ms，5,320 buffers/次；
--                    pg_stat_statements 均值 25–27 ms、3,549 buffers/次（压测期间 189 次）
--   v_inbox_status ：两张 inbox 各 Seq Scan 4.3 万行，14 ms，886 buffers/次（均值 20 ms、412 buffers/次）
--   pg_stat_user_tables：order_svc.outbox 190 次顺序扫描读了 412 万行；inventory/notification inbox 各 95 次读了 205 万行
--   v_job_latest   ：目前 ops.jobs 只有几十行，但每次运行插一行、从不清理（约 8 千行/天），DISTINCT ON 要排序全表；
--                    用 20 万行合成数据在回滚事务里实测，见文档。
--
-- 改法（视图列名、类型、顺序不变，只在末尾追加 is_estimate，CREATE OR REPLACE VIEW 允许追加列，原有 GRANT 保留）：
--   1) outbox：pending / dead 走已有的部分索引精确计数；published 行数用 ops.estimated_rows() 按
--      “reltuples / relpages × 当前页数” 估算（与规划器 estimate_rel_size 的做法一致），减去 pending、dead；
--      published 的 max_attempts 置 NULL（需要全表扫描才能得到，运维上也只关心 pending/dead 的重试次数），
--      oldest_created_at 取主键（UUIDv7，时间有序）最前的一条 published 行。payment_svc.outbox 同理，补一条 dead 部分索引。
--      表从未被 VACUUM/ANALYZE（reltuples = -1）时退回精确 count(*)——这种表一定很小。
--   2) inbox：每张 inbox 建 (event_type, received_at) 索引（inventory_svc.inbox 已有，原来从未被用到）。
--      事件类型用“递归 CTE 松散索引扫描”逐个取 min(event_type) > 上一个；last_5m 与 last_received_at 走索引范围；
--      total 用 estimated_rows × pg_stats 中该事件类型的 MCV 频率估算，类型不在 MCV 中（稀有）时精确计数（量小）。
--      last_5m 的代价与“近 5 分钟到达的消息数”成正比（300/s 时约 9 万条/表），与表的总行数无关。
--      读 pg_stats 需要对表有 SELECT 权限（视图里调用函数时以调用者身份检查），因此封装成 SECURITY DEFINER 函数。
--   3) jobs：同样用松散索引扫描逐个取 job_name，再 LATERAL 按 (job_name, started_at DESC) 索引取最新一条。
--
-- 写放大代价：order_svc.inbox、notification_svc.inbox 各多一个 B-tree（每条消息多一次索引插入），
-- payment_svc.outbox 多一个只含 dead 行的部分索引（正常情况下为空）。
--
-- 文档：
--   部分索引             https://www.postgresql.org/docs/19/indexes-partial.html
--   行数估算（reltuples/relpages）https://www.postgresql.org/docs/19/row-estimation-examples.html
--                        https://www.postgresql.org/docs/19/catalog-pg-class.html
--   pg_stats / MCV       https://www.postgresql.org/docs/19/view-pg-stats.html
--   递归 CTE             https://www.postgresql.org/docs/19/queries-with.html#QUERIES-WITH-RECURSIVE
--   松散索引扫描（Loose index scan）https://wiki.postgresql.org/wiki/Loose_indexscan
--   LATERAL              https://www.postgresql.org/docs/19/queries-table-expressions.html#QUERIES-LATERAL
--   CREATE OR REPLACE VIEW 只能追加列 https://www.postgresql.org/docs/19/sql-createview.html
--   视图中函数的权限检查 https://www.postgresql.org/docs/19/rules-privileges.html
--   SECURITY DEFINER     https://www.postgresql.org/docs/19/sql-createfunction.html#SQL-CREATEFUNCTION-SECURITY
--
-- 生产环境注意：大表上的 CREATE INDEX 请先在迁移窗口外用 CONCURRENTLY 建好（IF NOT EXISTS 会跳过），见 0018 的说明。
-- =============================================================================
SET ROLE app_owner;

-- inventory_svc.inbox 已有 inbox_type_received_idx (event_type, received_at DESC)，B-tree 可双向扫描，直接复用

-- ---- 表行数估算：与规划器相同的“密度 × 当前页数”，不扫表 ----
CREATE OR REPLACE FUNCTION ops.estimated_rows(p_rel regclass) RETURNS bigint
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT CASE
               WHEN c.reltuples < 0 OR c.relpages = 0 THEN NULL      -- 从未 VACUUM/ANALYZE：由调用方退回精确计数
               ELSE (c.reltuples / c.relpages
                     * (pg_relation_size(c.oid) / current_setting('block_size')::int))::bigint
           END
      FROM pg_class c
     WHERE c.oid = p_rel
$$;
COMMENT ON FUNCTION ops.estimated_rows(regclass) IS
    '按 reltuples/relpages × 当前页数估算表行数（同规划器）；未分析过时返回 NULL';

-- ---- outbox 状态 ----
CREATE OR REPLACE VIEW ops.v_outbox_status AS
WITH o_pending AS (
    SELECT count(*) AS n, max(attempt_count) AS max_attempts, min(created_at) AS oldest
      FROM order_svc.outbox WHERE status = 'pending'                -- outbox_pending_idx
), o_dead AS (
    SELECT count(*) AS n, max(attempt_count) AS max_attempts, min(created_at) AS oldest
      FROM order_svc.outbox WHERE status = 'dead'                   -- outbox_dead_idx
), o_pub AS (
    SELECT created_at AS oldest
      FROM order_svc.outbox WHERE status = 'published'
     ORDER BY id LIMIT 1                                            -- 主键顺序 ≈ 创建时间顺序（UUIDv7）
), p_pending AS (
    SELECT count(*) AS n, max(attempt_count) AS max_attempts, min(created_at) AS oldest
      FROM payment_svc.outbox WHERE status = 'pending'              -- payment_outbox_pending_idx
), p_dead AS (
    SELECT count(*) AS n, max(attempt_count) AS max_attempts, min(created_at) AS oldest
      FROM payment_svc.outbox WHERE status = 'dead'                 -- payment_outbox_dead_idx
), p_pub AS (
    SELECT created_at AS oldest
      FROM payment_svc.outbox WHERE status = 'published'
     ORDER BY id LIMIT 1
), est AS (
    SELECT ops.estimated_rows('order_svc.outbox'::regclass)   AS o_rows,
           ops.estimated_rows('payment_svc.outbox'::regclass) AS p_rows
), rows AS (
    SELECT 'order_svc'::text AS source, 'pending'::text AS status, n AS messages, max_attempts, oldest, false AS is_estimate
      FROM o_pending WHERE n > 0
    UNION ALL
    SELECT 'order_svc', 'dead', n, max_attempts, oldest, false FROM o_dead WHERE n > 0
    UNION ALL
    SELECT 'order_svc', 'published',
           CASE WHEN est.o_rows IS NULL
                THEN (SELECT count(*) FROM order_svc.outbox WHERE status = 'published')
                ELSE greatest(est.o_rows - o_pending.n - o_dead.n, 0) END,
           NULL::int, o_pub.oldest, est.o_rows IS NOT NULL
      FROM o_pub, o_pending, o_dead, est
    UNION ALL
    SELECT 'payment_svc', 'pending', n, max_attempts, oldest, false FROM p_pending WHERE n > 0
    UNION ALL
    SELECT 'payment_svc', 'dead', n, max_attempts, oldest, false FROM p_dead WHERE n > 0
    UNION ALL
    SELECT 'payment_svc', 'published',
           CASE WHEN est.p_rows IS NULL
                THEN (SELECT count(*) FROM payment_svc.outbox WHERE status = 'published')
                ELSE greatest(est.p_rows - p_pending.n - p_dead.n, 0) END,
           NULL::int, p_pub.oldest, est.p_rows IS NOT NULL
      FROM p_pub, p_pending, p_dead, est
)
SELECT source,
       status,
       messages,
       max_attempts,
       oldest AS oldest_created_at,
       extract(epoch FROM clock_timestamp() - oldest)::bigint AS oldest_age_seconds,
       is_estimate
  FROM rows;
COMMENT ON VIEW ops.v_outbox_status IS
    'outbox 积压：pending/dead 精确（部分索引）；published 为估算值（is_estimate），max_attempts 为 NULL。见 0020';

-- ---- inbox 状态 ----
-- 每个事件类型单独用“带字面量”的动态 SQL 计数：若写成一条带关联子查询的大查询，子查询里的
-- event_type = 外层值 是参数，规划器只能按 1/n_distinct 估算（2 种类型 → 50%），稀有类型的精确计数会被
-- 估成“半张表”而走顺序扫描（第一版就是这样，压测中 inventory_svc.inbox 因此被顺序扫描 96 次、读 626 万行）。
-- 字面量让规划器能用 MCV / 直方图，稀有类型估出几行，走索引。
--   规划器如何用统计信息估算：https://www.postgresql.org/docs/19/row-estimation-examples.html
--   EXECUTE + format()：     https://www.postgresql.org/docs/19/plpgsql-statements.html#PLPGSQL-STATEMENTS-EXECUTING-DYN
CREATE OR REPLACE FUNCTION ops.inbox_status()
RETURNS TABLE (consumer text, event_type text, total bigint, last_5m bigint, last_received_at timestamptz, is_estimate boolean)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    r       record;
    v_vals  text[];
    v_freqs real[];
    v_rows  bigint;
    v_freq  real;
    v_et    text;
BEGIN
    -- 表名来自下面的常量列表，format(%I / %L) 负责引用；不拼接任何外部输入
    FOR r IN SELECT * FROM (VALUES ('inventory_svc'::text, 'inventory_svc'::text, 'inbox'::text),
                                   ('order_svc',           'order_svc',           'inbox'),
                                   ('notification_svc',    'notification_svc',    'inbox')) v(consumer, nsp, rel)
    LOOP
        -- 该表 event_type 的 MCV（最常见值及其频率）；从未 ANALYZE 时为空 → 下面全部精确计数（此时表一定很小）
        v_vals := NULL; v_freqs := NULL;
        SELECT s.most_common_vals::text::text[], s.most_common_freqs INTO v_vals, v_freqs
          FROM pg_stats s
         WHERE s.schemaname = r.nsp AND s.tablename = r.rel AND s.attname = 'event_type';
        v_rows := ops.estimated_rows(format('%I.%I', r.nsp, r.rel)::regclass);

        -- 松散索引扫描：每次取 min(event_type) > 上一个，事件类型有几种就探查几次索引
        FOR v_et IN EXECUTE format($q$
                WITH RECURSIVE types AS (
                    SELECT min(event_type) AS et FROM %1$I.%2$I
                    UNION ALL
                    SELECT (SELECT min(i.event_type) FROM %1$I.%2$I i WHERE i.event_type > t.et)
                      FROM types t WHERE t.et IS NOT NULL
                ) SELECT et FROM types WHERE et IS NOT NULL$q$, r.nsp, r.rel)
        LOOP
            consumer   := r.consumer;
            event_type := v_et;
            v_freq     := v_freqs[array_position(v_vals, v_et)];
            IF v_rows IS NOT NULL AND v_freq IS NOT NULL THEN
                total       := round(v_rows * v_freq)::bigint;      -- 常见类型：估算，O(1)
                is_estimate := true;
            ELSE
                EXECUTE format('SELECT count(*) FROM %I.%I WHERE event_type = %L', r.nsp, r.rel, v_et)
                   INTO total;                                       -- 稀有类型：精确计数，量小且走索引
                is_estimate := false;
            END IF;
            -- 近 5 分钟条数（索引范围，代价与窗口内消息数成正比）与最后到达时间（索引倒序取 1 条）
            EXECUTE format($q$SELECT (SELECT count(*) FROM %1$I.%2$I
                                       WHERE event_type = %3$L AND received_at > now() - interval '5 minutes'),
                                     (SELECT max(received_at) FROM %1$I.%2$I WHERE event_type = %3$L)$q$,
                           r.nsp, r.rel, v_et)
               INTO last_5m, last_received_at;
            RETURN NEXT;
        END LOOP;
    END LOOP;
END
$fn$;
COMMENT ON FUNCTION ops.inbox_status() IS
    'inbox 吞吐：事件类型、近 5 分钟、最后到达时间走 (event_type, received_at) 索引；常见类型的 total 为估算（is_estimate）。见 0020';

CREATE OR REPLACE VIEW ops.v_inbox_status AS
SELECT consumer, event_type, total, last_5m, last_received_at, is_estimate
  FROM ops.inbox_status();

-- ---- 每个任务最近一次运行 ----
CREATE OR REPLACE VIEW ops.v_job_latest AS
WITH RECURSIVE names AS (                                   -- 松散索引扫描 jobs_name_started_idx
    (SELECT job_name FROM ops.jobs ORDER BY job_name LIMIT 1)
    UNION ALL
    SELECT (SELECT j.job_name FROM ops.jobs j WHERE j.job_name > n.job_name ORDER BY j.job_name LIMIT 1)
      FROM names n WHERE n.job_name IS NOT NULL
)
SELECT l.job_name, l.status, l.started_at, l.finished_at, l.affected, l.detail
  FROM names n
  CROSS JOIN LATERAL (
        SELECT j.job_name, j.status, j.started_at, j.finished_at, j.affected, j.detail
          FROM ops.jobs j
         WHERE j.job_name = n.job_name
         ORDER BY j.started_at DESC
         LIMIT 1) l
 WHERE n.job_name IS NOT NULL;

-- ---- 授权：视图里调用的函数按“查询视图的角色”检查 EXECUTE ----
REVOKE EXECUTE ON FUNCTION ops.estimated_rows(regclass), ops.inbox_status() FROM PUBLIC;
GRANT  EXECUTE ON FUNCTION ops.estimated_rows(regclass), ops.inbox_status()
    TO order_svc, notification_svc, bff_reader, analyst_ro;
