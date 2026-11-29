-- =============================================================================
-- 基线迁移 0014.2（冻结，勿改）：拆分自旧的 db/migrations/0014_kafka_outbox_analytics.sql
-- 归属：order。内容：outbox 的 Kafka 投递游标、v_outbox_kafka_status、归档 v2
-- 全新库：迁移执行器按全局版本序（0014.1、0014.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
SET ROLE app_owner;

-- ---- outbox：Kafka 投递游标 ----
-- 归档表是 LIKE outbox 建的分区表，必须同步加列（列顺序一致，INSERT ... SELECT * 才能对上）
ALTER TABLE order_svc.outbox    ADD COLUMN kafka_published_at timestamptz;
ALTER TABLE ops.outbox_archive  ADD COLUMN kafka_published_at timestamptz;
-- Kafka relay 只扫描未投递的行；按 id（UUIDv7，时间有序）顺序投递
CREATE INDEX outbox_kafka_pending_idx ON order_svc.outbox (id) WHERE kafka_published_at IS NULL;

-- Kafka 积压视图（对应 ops.v_outbox_status）
CREATE VIEW ops.v_outbox_kafka_status AS
SELECT count(*)                                                        AS pending,
       min(created_at)                                                 AS oldest_created_at,
       coalesce(extract(epoch FROM clock_timestamp() - min(created_at)), 0)::bigint AS oldest_age_seconds
FROM order_svc.outbox
WHERE kafka_published_at IS NULL;

-- 归档 v2：启用 Kafka 时，两条链路都投递完才归档
CREATE OR REPLACE PROCEDURE ops.archive_published_outbox_v2(
    p_older_than    interval DEFAULT interval '1 day',
    p_require_kafka boolean  DEFAULT true,
    INOUT p_moved   int      DEFAULT 0)
LANGUAGE plpgsql AS $$
BEGIN
    WITH moved AS (
        DELETE FROM order_svc.outbox
        WHERE status = 'published' AND published_at < clock_timestamp() - p_older_than
          AND (NOT p_require_kafka OR kafka_published_at IS NOT NULL)
        RETURNING *
    )
    INSERT INTO ops.outbox_archive SELECT * FROM moved;
    GET DIAGNOSTICS p_moved = ROW_COUNT;
END
$$;
REVOKE EXECUTE ON PROCEDURE ops.archive_published_outbox_v2(interval, boolean, int) FROM PUBLIC;
GRANT EXECUTE ON PROCEDURE ops.archive_published_outbox_v2(interval, boolean, int) TO order_svc;
GRANT SELECT ON ops.v_outbox_kafka_status TO order_svc;
