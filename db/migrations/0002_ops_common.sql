-- =============================================================================
-- 0002 公共函数：updated_at 触发器、按月分区维护
-- =============================================================================
-- 触发器文档：https://www.postgresql.org/docs/current/plpgsql-trigger.html
-- 声明式分区：https://www.postgresql.org/docs/current/ddl-partitioning.html
-- =============================================================================
SET ROLE app_owner;

-- 通用触发器函数：任何带 updated_at 列的表在 UPDATE 前自动刷新时间戳
CREATE OR REPLACE FUNCTION ops.tg_set_updated_at() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.updated_at := clock_timestamp();
    RETURN NEW;
END
$$;
COMMENT ON FUNCTION ops.tg_set_updated_at() IS '通用 BEFORE UPDATE 触发器：维护 updated_at';

-- 为按月 RANGE 分区的父表创建 [当前月 - months_back, 当前月 + months_ahead] 的子分区。
-- 幂等：分区已存在则跳过。可由定时任务（ops.jobs）周期调用。
CREATE OR REPLACE FUNCTION ops.ensure_monthly_partitions(
    p_parent      regclass,      -- 父表，例如 'order_svc.order_status_history'
    p_months_back int DEFAULT 1,
    p_months_ahead int DEFAULT 3
) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
    v_schema  text;
    v_table   text;
    v_start   date;
    v_end     date;
    v_name    text;
    v_created int := 0;
BEGIN
    SELECT n.nspname, c.relname INTO v_schema, v_table
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE c.oid = p_parent;

    FOR i IN -p_months_back .. p_months_ahead LOOP
        v_start := (date_trunc('month', now()) + make_interval(months => i))::date;
        v_end   := (v_start + interval '1 month')::date;
        v_name  := format('%s_p%s', v_table, to_char(v_start, 'YYYYMM'));
        IF to_regclass(format('%I.%I', v_schema, v_name)) IS NULL THEN
            EXECUTE format(
                'CREATE TABLE %I.%I PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
                v_schema, v_name, p_parent, v_start, v_end);
            v_created := v_created + 1;
        END IF;
    END LOOP;
    RETURN v_created;
END
$$;
COMMENT ON FUNCTION ops.ensure_monthly_partitions(regclass, int, int) IS '幂等地为按月分区表补齐子分区，返回新建数量';

-- 后台任务运行记录：用于“观察任务状态”（outbox relay、过期预占释放、物化视图刷新等）
CREATE TABLE ops.jobs (
    id          uuid PRIMARY KEY DEFAULT uuidv7(),
    job_name    text        NOT NULL,
    status      text        NOT NULL CHECK (status IN ('running','succeeded','failed')),
    started_at  timestamptz NOT NULL DEFAULT clock_timestamp(),
    finished_at timestamptz,
    affected    int,
    detail      text,
    CHECK (finished_at IS NULL OR finished_at >= started_at)
);
-- 联合索引：按任务名查最近运行记录
CREATE INDEX jobs_name_started_idx ON ops.jobs (job_name, started_at DESC);
COMMENT ON TABLE ops.jobs IS '后台任务运行记录（任务状态可观测）';

-- 记录一次任务运行（短事务，供各服务调用）
CREATE OR REPLACE FUNCTION ops.record_job(p_job text, p_status text, p_started timestamptz, p_affected int, p_detail text)
RETURNS uuid LANGUAGE sql AS $$
    INSERT INTO ops.jobs (job_name, status, started_at, finished_at, affected, detail)
    VALUES (p_job, p_status, p_started, clock_timestamp(), p_affected, p_detail)
    RETURNING id;
$$;
