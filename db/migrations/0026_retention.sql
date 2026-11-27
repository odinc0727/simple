-- =============================================================================
-- 0026 消息表与运维表的保留策略（retention）：payment outbox 归档、inbox / ops.jobs 清理、
--      归档分区按月删除、按月分区表提前补分区
-- =============================================================================
-- 现状（迁移前）：
--   * order_svc.outbox    由 order 服务每分钟 CALL ops.archive_published_outbox_v2 搬到 ops.outbox_archive（0006/0014/0017）；
--                         但 ops.outbox_archive 只建到“迁移当月 + 3 个月”，没有任何任务补新分区，也没有任何任务删旧分区，
--                         过了第 4 个月归档行全部落进 DEFAULT 分区，“整月 DROP 做保留”就做不成了。
--   * payment_svc.outbox  没有归档：已投递行永远留在热表里（K8S 压测后 57.5 万行）。
--   * 四张 inbox           order / inventory / notification / analytics 从不清理，行数只增不减。
--   * ops.jobs            每个任务每分钟一行，从不清理（约 8 千行/天，见 0020）。
--   * order_svc.order_status_history 同样只建到“迁移当月 + 3 个月”。
--
-- 本迁移新增 ops.run_retention()：一次调用做完下面全部动作，每类最多处理 p_batch 行（有界、短事务），
--   积压多时靠周期调用（order 服务每分钟一次）逐步追平，不会一次删几十万行把 IO 打满。
--   1) 补分区：order_status_history、outbox_archive、payment_outbox_archive 都保证“当月 + 未来 3 个月”存在。
--   2) payment_svc.outbox：status='published' 且 published_at 早于 p_outbox_keep（默认 1 天，与 order 一致）的行
--      搬到新的按月分区表 ops.payment_outbox_archive（同一语句 DELETE … RETURNING → INSERT，原子）。
--      pending / dead 行不动：pending 还要投递，dead 要人工处理（docs/runbooks/outbox-dlq.md）。
--   3) inbox：received_at 早于 p_inbox_keep（默认 14 天）的行删除。
--      为什么是 14 天：inbox 是“去重窗口”，只要重复投递还可能到达，对应行就必须还在。
--        - RabbitMQ：重复只来自“relay 发布后、标记 published 前崩溃”和“消费者处理完、ack 前断线”，都在秒级到分钟级；
--          死信队列里的消息本来就没处理成功（inbox 没有它的行），重放与 inbox 保留期无关。
--        - Kafka：analytics 若把消费位点重置到 earliest，会重读主题里保留的全部事件；主题 retention.ms = 7 天
--          （deploy/k8s/kafka/kafka.yaml、compose kafka-init），所以 inbox 至少要留 7 天，取 2 倍余量 = 14 天。
--   4) ops.jobs：started_at 早于 p_jobs_keep（默认 14 天）的运行记录删除。
--   5) 归档分区：ops.outbox_archive / ops.payment_outbox_archive 中“整月都早于 p_archive_months 个月前”的分区
--      先 DETACH 再 DROP（默认保留 3 个完整月）。整月删分区不产生死元组，也不需要 VACUUM。
--
-- 并发：order 服务多副本都会调用；pg_try_advisory_xact_lock 保证同一时刻只有一个调用真正干活，其余立即返回 skipped。
-- 权限：SECURITY DEFINER（属主 app_owner，表的属主也是 app_owner），search_path 固定为 pg_catalog, pg_temp，
--   调用方只拿到“执行这一个过程”的权限，不需要对 payment / inventory / notification / analytics 的表有任何直接权限。
--   SECURITY DEFINER 过程内不能 COMMIT，所以整次调用是一个事务——这也是要按批（p_batch）限量的原因。
-- 返回：p_report jsonb，例如 {"skipped":false,"partitions_created":1,"payment_outbox_archived":5000,
--        "inbox_deleted":{"order_svc":0,...},"jobs_deleted":120,"partitions_dropped":["ops.outbox_archive_p202607"],
--        "archive_cutoff":"2026-08-01","errors":[]}
--
-- 文档：
--   声明式分区 / DETACH / DROP 做数据保留 https://www.postgresql.org/docs/current/ddl-partitioning.html#DDL-PARTITIONING-DECLARATIVE-MAINTENANCE
--   咨询锁                     https://www.postgresql.org/docs/current/explicit-locking.html#ADVISORY-LOCKS
--   pg_try_advisory_xact_lock  https://www.postgresql.org/docs/current/functions-admin.html#FUNCTIONS-ADVISORY-LOCKS
--   SECURITY DEFINER 与 search_path https://www.postgresql.org/docs/current/sql-createprocedure.html
--                              https://www.postgresql.org/docs/current/sql-createfunction.html#SQL-CREATEFUNCTION-SECURITY
--   过程中的事务控制（SECURITY DEFINER 不允许 COMMIT）https://www.postgresql.org/docs/current/plpgsql-transactions.html
--   B-tree 跳跃扫描（PG18+，inbox 清理复用 (event_type, received_at) 索引）https://www.postgresql.org/docs/current/indexes-multicolumn.html
--   DELETE … RETURNING         https://www.postgresql.org/docs/current/dml-returning.html
-- =============================================================================
SET ROLE app_owner;

-- ---- payment outbox 归档表：与 ops.outbox_archive 相同的按月 RANGE 分区 ----
CREATE TABLE ops.payment_outbox_archive (
    LIKE payment_svc.outbox INCLUDING DEFAULTS INCLUDING CONSTRAINTS
) PARTITION BY RANGE (created_at);
ALTER TABLE ops.payment_outbox_archive ADD PRIMARY KEY (id, created_at);
CREATE TABLE ops.payment_outbox_archive_default PARTITION OF ops.payment_outbox_archive DEFAULT;
SELECT ops.ensure_monthly_partitions('ops.payment_outbox_archive', 1, 3);
COMMENT ON TABLE ops.payment_outbox_archive IS '已投递的 payment_svc.outbox 行（ops.run_retention 搬入，按月分区，整月 DROP 做保留）';

-- ---- 支撑索引 ----
-- payment 归档按 published_at 找“已投递且超过保留期”的行（与 order 的 outbox_published_at_idx 对应，0017）
CREATE INDEX IF NOT EXISTS payment_outbox_published_at_idx
    ON payment_svc.outbox (published_at) WHERE status = 'published';
-- analytics_svc.inbox 原来只有主键；其余三张 inbox 已有 (event_type, received_at) 索引（0004、0020），
--   清理时 WHERE 只有 received_at，靠 PG18+ 的 B-tree 跳跃扫描（event_type 只有几个取值）走索引。
CREATE INDEX IF NOT EXISTS analytics_inbox_type_received_idx
    ON analytics_svc.inbox (event_type, received_at);

-- ---- 内部工具：按“received_at 早于 cutoff”分批删除某张 inbox，返回删除行数 ----
CREATE OR REPLACE FUNCTION ops.purge_inbox(p_table regclass, p_cutoff timestamptz, p_batch int) RETURNS int
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_n int;
BEGIN
    -- 先用索引（received_at 范围，PG18+ 跳跃扫描）取出 p_batch 个过期主键，再按主键删：每次调用的工作量有上限。
    -- 不写 ORDER BY：哪一批过期行先删无所谓，加了排序反而要先把所有过期行取出来排序。
    EXECUTE format(
        'DELETE FROM %s WHERE event_id IN (SELECT event_id FROM %s WHERE received_at < $1 LIMIT $2)',
        p_table, p_table)
    USING p_cutoff, p_batch;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    RETURN v_n;
END
$$;
REVOKE EXECUTE ON FUNCTION ops.purge_inbox(regclass, timestamptz, int) FROM PUBLIC;

-- ---- 内部工具：删除按月分区表中整月早于 cutoff 的子分区（DETACH + DROP），返回被删分区名 ----
--   只处理名字形如 <父表>_pYYYYMM 的分区（ensure_monthly_partitions 的命名），DEFAULT 分区永远不动。
CREATE OR REPLACE FUNCTION ops.drop_monthly_partitions_before(p_parent regclass, p_cutoff date) RETURNS text[]
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    r       record;
    v_month date;
    v_out   text[] := '{}';
BEGIN
    FOR r IN
        SELECT c.oid::regclass AS part, n.nspname, c.relname
        FROM pg_inherits i
        JOIN pg_class c ON c.oid = i.inhrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE i.inhparent = p_parent AND c.relname ~ '_p[0-9]{6}$'
        ORDER BY c.relname
    LOOP
        v_month := to_date(right(r.relname, 6), 'YYYYMM');
        -- 分区覆盖 [v_month, v_month + 1 个月)；整个月都早于 cutoff 才删
        IF (v_month + interval '1 month')::date <= p_cutoff THEN
            EXECUTE format('ALTER TABLE %s DETACH PARTITION %s', p_parent, r.part);
            EXECUTE format('DROP TABLE %I.%I', r.nspname, r.relname);
            v_out := v_out || format('%s.%s', r.nspname, r.relname);
        END IF;
    END LOOP;
    RETURN v_out;
END
$$;
REVOKE EXECUTE ON FUNCTION ops.drop_monthly_partitions_before(regclass, date) FROM PUBLIC;

-- ---- 入口：一次有界的保留维护 ----
CREATE OR REPLACE PROCEDURE ops.run_retention(
    p_outbox_keep    interval DEFAULT interval '1 day',
    p_inbox_keep     interval DEFAULT interval '14 days',
    p_jobs_keep      interval DEFAULT interval '14 days',
    p_archive_months int      DEFAULT 3,
    p_batch          int      DEFAULT 5000,
    INOUT p_report   jsonb    DEFAULT NULL)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_created int := 0;
    v_moved   int := 0;
    v_jobs    int := 0;
    v_inbox   jsonb := '{}';
    v_dropped text[] := '{}';
    v_cutoff  date;
    v_errors  text[] := '{}';
    t         regclass;
BEGIN
    -- 多副本互斥：拿不到锁说明另一副本正在做，直接返回
    IF NOT pg_try_advisory_xact_lock(hashtext('ops.run_retention')) THEN
        p_report := jsonb_build_object('skipped', true);
        RETURN;
    END IF;

    -- 1) 补分区（幂等）。每张表单独放在子事务里：DEFAULT 分区里已有落在新分区范围内的行时 CREATE … PARTITION OF
    --    会报错（新分区的约束与 DEFAULT 中的行冲突），这时记下错误继续做后面的清理，而不是整次回滚；
    --    该错误需要人工把 DEFAULT 中的行搬走后再补分区（docs/runbooks/outbox-dlq.md「保留策略」）。
    FOREACH t IN ARRAY ARRAY['order_svc.order_status_history', 'ops.outbox_archive',
                             'ops.payment_outbox_archive']::regclass[] LOOP
        BEGIN
            v_created := v_created + ops.ensure_monthly_partitions(t, 0, 3);
        EXCEPTION WHEN OTHERS THEN
            v_errors := v_errors || format('%s: %s', t, SQLERRM);
        END;
    END LOOP;

    -- 2) payment outbox → 归档（走 payment_outbox_published_at_idx）
    WITH victims AS (
        SELECT id FROM payment_svc.outbox
        WHERE status = 'published' AND published_at < now() - p_outbox_keep
        ORDER BY published_at
        LIMIT p_batch
    ), moved AS (
        DELETE FROM payment_svc.outbox o USING victims v
        WHERE o.id = v.id
        RETURNING o.*
    )
    INSERT INTO ops.payment_outbox_archive SELECT * FROM moved;
    GET DIAGNOSTICS v_moved = ROW_COUNT;

    -- 3) inbox 去重窗口之外的行
    FOREACH t IN ARRAY ARRAY['order_svc.inbox', 'inventory_svc.inbox', 'notification_svc.inbox',
                             'analytics_svc.inbox']::regclass[] LOOP
        v_inbox := v_inbox || jsonb_build_object(split_part(t::text, '.', 1),
                                                 ops.purge_inbox(t, now() - p_inbox_keep, p_batch));
    END LOOP;

    -- 4) 任务运行记录：主键是 UUIDv7（时间有序），按主键顺序扫描时最老的行排在最前，LIMIT 很快凑满
    DELETE FROM ops.jobs WHERE id IN (
        SELECT id FROM ops.jobs WHERE started_at < now() - p_jobs_keep ORDER BY id LIMIT p_batch);
    GET DIAGNOSTICS v_jobs = ROW_COUNT;

    -- 5) 归档分区：保留 p_archive_months 个完整月 + 当月
    v_cutoff := (date_trunc('month', now()) - make_interval(months => p_archive_months))::date;
    v_dropped := ops.drop_monthly_partitions_before('ops.outbox_archive', v_cutoff)
              || ops.drop_monthly_partitions_before('ops.payment_outbox_archive', v_cutoff);

    p_report := jsonb_build_object(
        'skipped', false,
        'partitions_created', v_created,
        'payment_outbox_archived', v_moved,
        'inbox_deleted', v_inbox,
        'jobs_deleted', v_jobs,
        'partitions_dropped', to_jsonb(v_dropped),
        'archive_cutoff', v_cutoff,
        'errors', to_jsonb(v_errors));
END
$$;
COMMENT ON PROCEDURE ops.run_retention(interval, interval, interval, int, int, jsonb)
    IS '有界的保留维护：补分区、payment outbox 归档、inbox / ops.jobs 清理、删除过期归档分区（order 服务每分钟调用）';
REVOKE EXECUTE ON PROCEDURE ops.run_retention(interval, interval, interval, int, int, jsonb) FROM PUBLIC;
GRANT EXECUTE ON PROCEDURE ops.run_retention(interval, interval, interval, int, int, jsonb) TO order_svc;
