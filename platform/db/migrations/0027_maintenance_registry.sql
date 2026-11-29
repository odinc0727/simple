-- =============================================================================
-- 0027（platform）维护注册表：平台的运维视图与保留维护不再写死任何服务的表
-- =============================================================================
-- 之前的问题（服务边界）：
--   ops.v_outbox_status 直接查 order_svc.outbox、payment_svc.outbox；ops.inbox_status() 写死三张 inbox；
--   ops.run_retention 写死 payment_svc.outbox、四张 inbox、order_svc.order_status_history 与两张归档表；
--   ops.v_stock_levels / ops.v_product_available 直接读 inventory_svc.stock。
--   平台 schema 静态依赖服务表 = 任何服务改表都可能破坏平台，服务无法各自演进。
-- 现在：
--   各服务在自己的迁移里调用 ops.register_outbox / ops.register_inbox / ops.register_partitioned 登记自己的表，
--   平台的状态函数与保留维护按注册表用动态 SQL 处理（format(%s) 引用 regclass，不拼接外部输入）。
--   约定（各服务登记前保证）：
--     outbox：列 id uuid（UUIDv7）、status、attempt_count、created_at、published_at；
--             有 (available_at, id) WHERE status='pending' 与 (created_at) WHERE status='dead' 两个部分索引；
--             登记了 archive 的，归档表与 outbox 列顺序一致（LIKE outbox 建表），按 created_at 月分区。
--     inbox： 列 event_id、event_type、received_at，有 (event_type, received_at) 索引。
--   regclass 列只校验“登记时表存在”，不建立依赖（pg_depend），服务删改表不会被平台阻挡；
--   表被删除后对应行由维护过程跳过并记入 errors。
-- 兼容：v_outbox_status / v_inbox_status 的列不变；ops.run_retention 的签名不变（返回报告的结构有变化，见下）。
-- ops.v_stock_levels 无人使用，直接删除（库存水位改由 inventory_svc.v_stock_levels 提供）；
-- ops.v_product_available 的删除放在 0028（契约收缩，先让 BFF 改走 inventory gRPC）。
-- 文档：regclass  https://www.postgresql.org/docs/current/datatype-oid.html
--       动态 SQL  https://www.postgresql.org/docs/current/plpgsql-statements.html#PLPGSQL-STATEMENTS-EXECUTING-DYN
--       pg_depend https://www.postgresql.org/docs/current/catalog-pg-depend.html
-- =============================================================================

-- 平台维护进程（platform/db/maintenance）的登录角色；建角色需要迁移用户（超级用户）身份，所以在 SET ROLE 之前。
-- 与其他角色相同：密码先占位为角色名，由迁移执行器用 DB_PASSWORD_MAINTENANCE_SVC 覆盖。
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'maintenance_svc') THEN
        CREATE ROLE maintenance_svc LOGIN PASSWORD 'maintenance_svc';
    END IF;
END
$$;
SET ROLE app_owner;

CREATE TABLE ops.outbox_registry (
    source       text PRIMARY KEY,                 -- 展示名，通常就是服务 schema（order_svc / payment_svc）
    outbox       regclass NOT NULL UNIQUE,
    archive      regclass,                          -- NULL：平台不归档（服务自己归档，例如 order 需要等 Kafka 投递）
    archive_keep interval NOT NULL DEFAULT interval '1 day',   -- 已投递多久后搬入 archive
    registered_at timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE ops.outbox_registry IS '各服务登记的 outbox（ops.outbox_status / run_retention 按此处理），见 0027';

CREATE TABLE ops.inbox_registry (
    consumer     text PRIMARY KEY,                 -- 展示名，通常就是服务 schema
    inbox        regclass NOT NULL UNIQUE,
    keep         interval,                          -- NULL：用 run_retention 的 p_inbox_keep（默认 14 天）
    registered_at timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE ops.inbox_registry IS '各服务登记的 inbox（ops.inbox_status / run_retention 按此处理），见 0027';

CREATE TABLE ops.partition_registry (
    parent       regclass PRIMARY KEY,             -- 按 created_at / changed_at 月 RANGE 分区的父表
    months_ahead int NOT NULL DEFAULT 3 CHECK (months_ahead BETWEEN 0 AND 24),
    keep_months  int CHECK (keep_months > 0),       -- NULL：永不删除旧分区
    registered_at timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE ops.partition_registry IS '各服务登记的按月分区表（run_retention 补未来分区、删过期分区），见 0027';

-- ---- 登记接口（服务迁移调用；幂等，重复调用更新参数）----
CREATE OR REPLACE FUNCTION ops.register_outbox(p_source text, p_outbox regclass, p_archive regclass DEFAULT NULL,
                                               p_archive_keep interval DEFAULT interval '1 day') RETURNS void
LANGUAGE sql AS $$
    INSERT INTO ops.outbox_registry (source, outbox, archive, archive_keep)
    VALUES (p_source, p_outbox, p_archive, p_archive_keep)
    ON CONFLICT (source) DO UPDATE SET outbox = EXCLUDED.outbox, archive = EXCLUDED.archive, archive_keep = EXCLUDED.archive_keep;
$$;
CREATE OR REPLACE FUNCTION ops.register_inbox(p_consumer text, p_inbox regclass, p_keep interval DEFAULT NULL) RETURNS void
LANGUAGE sql AS $$
    INSERT INTO ops.inbox_registry (consumer, inbox, keep) VALUES (p_consumer, p_inbox, p_keep)
    ON CONFLICT (consumer) DO UPDATE SET inbox = EXCLUDED.inbox, keep = EXCLUDED.keep;
$$;
CREATE OR REPLACE FUNCTION ops.register_partitioned(p_parent regclass, p_months_ahead int DEFAULT 3, p_keep_months int DEFAULT NULL)
RETURNS void LANGUAGE sql AS $$
    INSERT INTO ops.partition_registry (parent, months_ahead, keep_months) VALUES (p_parent, p_months_ahead, p_keep_months)
    ON CONFLICT (parent) DO UPDATE SET months_ahead = EXCLUDED.months_ahead, keep_months = EXCLUDED.keep_months;
$$;
REVOKE EXECUTE ON FUNCTION ops.register_outbox(text, regclass, regclass, interval),
                           ops.register_inbox(text, regclass, interval),
                           ops.register_partitioned(regclass, int, int) FROM PUBLIC;

-- ---- outbox 状态：与 0020 相同的算法（pending/dead 走部分索引精确计数；published 估算），逐个登记的 outbox ----
CREATE OR REPLACE FUNCTION ops.outbox_status()
RETURNS TABLE (source text, status text, messages bigint, max_attempts int, oldest_created_at timestamptz,
               oldest_age_seconds bigint, is_estimate boolean)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    r       record;
    v_n     bigint;
    v_max   int;
    v_old   timestamptz;
    v_pn    bigint := 0;
    v_dn    bigint := 0;
    v_rows  bigint;
BEGIN
    FOR r IN SELECT o.source, o.outbox FROM ops.outbox_registry o
              WHERE to_regclass(o.outbox::text) IS NOT NULL ORDER BY o.source
    LOOP
        v_pn := 0; v_dn := 0;
        -- pending / dead：部分索引上的精确计数，只在非 0 时输出（与 0020 一致）
        FOREACH status IN ARRAY ARRAY['pending', 'dead'] LOOP
            EXECUTE format('SELECT count(*), max(attempt_count), min(created_at) FROM %s WHERE status = %L', r.outbox, status)
               INTO v_n, v_max, v_old;
            IF status = 'pending' THEN v_pn := v_n; ELSE v_dn := v_n; END IF;
            IF v_n > 0 THEN
                source := r.source; messages := v_n; max_attempts := v_max; oldest_created_at := v_old;
                oldest_age_seconds := extract(epoch FROM clock_timestamp() - v_old)::bigint; is_estimate := false;
                RETURN NEXT;
            END IF;
        END LOOP;
        -- published：表行数估算 − pending − dead；从未 ANALYZE 时精确计数（此时表一定很小）
        status := 'published';
        v_rows := ops.estimated_rows(r.outbox);
        IF v_rows IS NULL THEN
            EXECUTE format('SELECT count(*) FROM %s WHERE status = %L', r.outbox, 'published') INTO messages;
            is_estimate := false;
        ELSE
            messages := greatest(v_rows - v_pn - v_dn, 0);
            is_estimate := true;
        END IF;
        -- 主键（UUIDv7）顺序 ≈ 创建时间顺序：取最前一条 published 行的 created_at
        EXECUTE format('SELECT created_at FROM %s WHERE status = %L ORDER BY id LIMIT 1', r.outbox, 'published') INTO v_old;
        source := r.source; max_attempts := NULL; oldest_created_at := v_old;
        oldest_age_seconds := extract(epoch FROM clock_timestamp() - v_old)::bigint;
        RETURN NEXT;
    END LOOP;
END
$fn$;
COMMENT ON FUNCTION ops.outbox_status() IS
    '登记的 outbox 积压：pending/dead 精确（部分索引）；published 为估算值（is_estimate），max_attempts 为 NULL。见 0020、0027';

CREATE OR REPLACE VIEW ops.v_outbox_status AS
SELECT source, status, messages, max_attempts, oldest_created_at, oldest_age_seconds, is_estimate
  FROM ops.outbox_status();
COMMENT ON VIEW ops.v_outbox_status IS
    'outbox 积压（按 ops.outbox_registry）：pending/dead 精确；published 为估算值（is_estimate）。见 0020、0027';

-- ---- inbox 状态：与 0020 相同的算法，表来自注册表 ----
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
    FOR r IN SELECT i.consumer, n.nspname AS nsp, c.relname AS rel, i.inbox
               FROM ops.inbox_registry i
               JOIN pg_class c ON c.oid = i.inbox
               JOIN pg_namespace n ON n.oid = c.relnamespace
              ORDER BY i.consumer
    LOOP
        v_vals := NULL; v_freqs := NULL;
        SELECT s.most_common_vals::text::text[], s.most_common_freqs INTO v_vals, v_freqs
          FROM pg_stats s
         WHERE s.schemaname = r.nsp AND s.tablename = r.rel AND s.attname = 'event_type';
        v_rows := ops.estimated_rows(r.inbox);
        FOR v_et IN EXECUTE format($q$
                WITH RECURSIVE types AS (
                    SELECT min(event_type) AS et FROM %1$s
                    UNION ALL
                    SELECT (SELECT min(i.event_type) FROM %1$s i WHERE i.event_type > t.et)
                      FROM types t WHERE t.et IS NOT NULL
                ) SELECT et FROM types WHERE et IS NOT NULL$q$, r.inbox)
        LOOP
            consumer   := r.consumer;
            event_type := v_et;
            v_freq     := v_freqs[array_position(v_vals, v_et)];
            IF v_rows IS NOT NULL AND v_freq IS NOT NULL THEN
                total       := round(v_rows * v_freq)::bigint;
                is_estimate := true;
            ELSE
                EXECUTE format('SELECT count(*) FROM %s WHERE event_type = %L', r.inbox, v_et) INTO total;
                is_estimate := false;
            END IF;
            EXECUTE format($q$SELECT (SELECT count(*) FROM %1$s
                                       WHERE event_type = %2$L AND received_at > now() - interval '5 minutes'),
                                     (SELECT max(received_at) FROM %1$s WHERE event_type = %2$L)$q$,
                           r.inbox, v_et)
               INTO last_5m, last_received_at;
            RETURN NEXT;
        END LOOP;
    END LOOP;
END
$fn$;
COMMENT ON FUNCTION ops.inbox_status() IS
    '登记的 inbox 吞吐：事件类型、近 5 分钟、最后到达时间走 (event_type, received_at) 索引；常见类型 total 为估算。见 0020、0027';

-- ---- 保留维护：签名不变，全部按注册表 ----
-- 报告（p_report）：skipped、partitions_created、outbox_archived {source: 行数}、inbox_deleted {consumer: 行数}、
--   jobs_deleted、partitions_dropped [分区名]、errors [文本]。单个表出错只记入 errors，不影响其余表。
CREATE OR REPLACE PROCEDURE ops.run_retention(
    p_outbox_keep    interval DEFAULT interval '1 day',     -- 兼容旧签名；归档保留期以 outbox_registry.archive_keep 为准
    p_inbox_keep     interval DEFAULT interval '14 days',   -- inbox_registry.keep 为 NULL 时使用
    p_jobs_keep      interval DEFAULT interval '14 days',
    p_archive_months int      DEFAULT 3,                     -- 兼容旧签名；删除旧分区以 partition_registry.keep_months 为准
    p_batch          int      DEFAULT 5000,
    INOUT p_report   jsonb    DEFAULT NULL)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_created int := 0;
    v_n       int;
    v_jobs    int := 0;
    v_archived jsonb := '{}';
    v_inbox   jsonb := '{}';
    v_dropped text[] := '{}';
    v_errors  text[] := '{}';
    r         record;
BEGIN
    -- 多个维护进程同时调用时只有一个真正执行（事务级咨询锁，事务结束自动释放）
    IF NOT pg_try_advisory_xact_lock(hashtext('ops.run_retention')) THEN
        p_report := jsonb_build_object('skipped', true);
        RETURN;
    END IF;

    -- 1) 补未来分区
    FOR r IN SELECT parent, months_ahead FROM ops.partition_registry ORDER BY parent::text LOOP
        BEGIN
            v_created := v_created + ops.ensure_monthly_partitions(r.parent, 0, r.months_ahead);
        EXCEPTION WHEN OTHERS THEN
            v_errors := v_errors || format('partition %s: %s', r.parent, SQLERRM);
        END;
    END LOOP;

    -- 2) 已投递的 outbox 行搬入归档（只处理登记了 archive 的）
    FOR r IN SELECT source, outbox, archive, archive_keep FROM ops.outbox_registry WHERE archive IS NOT NULL ORDER BY source LOOP
        BEGIN
            EXECUTE format($q$
                WITH victims AS (
                    SELECT id FROM %1$s
                     WHERE status = 'published' AND published_at < now() - $1
                     ORDER BY published_at
                     LIMIT $2
                ), moved AS (
                    DELETE FROM %1$s o USING victims v WHERE o.id = v.id RETURNING o.*
                )
                INSERT INTO %2$s SELECT * FROM moved$q$, r.outbox, r.archive)
            USING r.archive_keep, p_batch;
            GET DIAGNOSTICS v_n = ROW_COUNT;
            v_archived := v_archived || jsonb_build_object(r.source, v_n);
        EXCEPTION WHEN OTHERS THEN
            v_errors := v_errors || format('outbox %s: %s', r.source, SQLERRM);
        END;
    END LOOP;

    -- 3) inbox 超过保留期的去重记录
    FOR r IN SELECT consumer, inbox, coalesce(keep, p_inbox_keep) AS keep FROM ops.inbox_registry ORDER BY consumer LOOP
        BEGIN
            v_inbox := v_inbox || jsonb_build_object(r.consumer, ops.purge_inbox(r.inbox, now() - r.keep, p_batch));
        EXCEPTION WHEN OTHERS THEN
            v_errors := v_errors || format('inbox %s: %s', r.consumer, SQLERRM);
        END;
    END LOOP;

    -- 4) 平台自己的任务记录
    DELETE FROM ops.jobs WHERE id IN (
        SELECT id FROM ops.jobs WHERE started_at < now() - p_jobs_keep ORDER BY id LIMIT p_batch);
    GET DIAGNOSTICS v_jobs = ROW_COUNT;

    -- 5) 删除整月早于保留期的分区
    FOR r IN SELECT parent, keep_months FROM ops.partition_registry WHERE keep_months IS NOT NULL ORDER BY parent::text LOOP
        BEGIN
            v_dropped := v_dropped || ops.drop_monthly_partitions_before(
                r.parent, (date_trunc('month', now()) - make_interval(months => r.keep_months))::date);
        EXCEPTION WHEN OTHERS THEN
            v_errors := v_errors || format('drop partitions %s: %s', r.parent, SQLERRM);
        END;
    END LOOP;

    p_report := jsonb_build_object(
        'skipped', false,
        'partitions_created', v_created,
        'outbox_archived', v_archived,
        'inbox_deleted', v_inbox,
        'jobs_deleted', v_jobs,
        'partitions_dropped', to_jsonb(v_dropped),
        'errors', to_jsonb(v_errors));
END
$$;
COMMENT ON PROCEDURE ops.run_retention(interval, interval, interval, int, int, jsonb)
    IS '按注册表的保留维护：补分区、outbox 归档、inbox / ops.jobs 清理、删除过期分区（platform/db/maintenance 每分钟调用）。见 0027';

-- ---- maintenance_svc：只能执行保留维护过程与记录任务 ----
GRANT USAGE ON SCHEMA ops TO maintenance_svc;
GRANT EXECUTE ON PROCEDURE ops.run_retention(interval, interval, interval, int, int, jsonb) TO maintenance_svc;
GRANT EXECUTE ON FUNCTION ops.record_job(text, text, timestamptz, int, text) TO maintenance_svc;
GRANT SELECT, INSERT ON ops.jobs TO maintenance_svc;
GRANT SELECT ON ops.outbox_registry, ops.inbox_registry, ops.partition_registry TO maintenance_svc, analyst_ro;

-- ---- 边界清理 ----
-- 库存水位视图直接读 inventory_svc（平台不应依赖服务表），且没有任何代码使用 → 删除；替代：inventory_svc.v_stock_levels
DROP VIEW IF EXISTS ops.v_stock_levels;
-- notification 服务从不读客户表（它只用事件里的数据），收回 0007 的列级授权
REVOKE SELECT (id, name, email) ON catalog.customers FROM notification_svc;
REVOKE USAGE ON SCHEMA catalog FROM notification_svc;
