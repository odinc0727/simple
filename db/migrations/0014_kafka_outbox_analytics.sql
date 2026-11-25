-- =============================================================================
-- 0014 M8：订单事件同时投递到 Kafka（分析 / CDC 旁路），RabbitMQ 仍是主链路
-- =============================================================================
-- 设计：同一张 order_svc.outbox，两条相互独立的投递"游标"
--   status / published_at          → RabbitMQ relay（业务主链路：库存、通知、支付 Saga）
--   kafka_published_at (NULL=未投)  → Kafka relay（分析旁路：analytics 消费者，可回放）
-- 两者互不阻塞：Kafka 故障不影响 RabbitMQ 投递与下单；反之亦然。
-- 归档（ops.archive_published_outbox_v2）在启用 Kafka 时要求两边都已投递才搬走，
-- 未启用 Kafka 的部署继续调用旧过程 ops.archive_published_outbox，行为不变。
--
-- 为什么不另建一张 kafka_outbox 表 / 触发器复制：同一行两个游标避免了双写放大与一致性问题，
-- 业务函数 place_order 等无需修改；代价是 outbox 行在 Kafka 不可用时不能归档（可接受，见 docs/kafka.md）。
--
-- 文档：
--   ALTER TABLE ... ADD COLUMN（无默认值时只改目录，不重写表）：https://www.postgresql.org/docs/current/sql-altertable.html
--   部分索引：https://www.postgresql.org/docs/current/indexes-partial.html
-- =============================================================================

-- analytics 服务的登录角色（仅本地开发用密码，与 0001 / 0012 相同约定）
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'analytics_svc') THEN
        CREATE ROLE analytics_svc LOGIN PASSWORD 'analytics_svc';
    END IF;
END
$$;
CREATE SCHEMA IF NOT EXISTS analytics_svc AUTHORIZATION app_owner;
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

-- ---- analytics_svc：Kafka 消费者的读模型 ----
-- inbox：event_id 去重（Kafka 至少一次 + 消费组再均衡都会导致重复）
CREATE TABLE analytics_svc.inbox (
    event_id    uuid PRIMARY KEY,
    event_type  text NOT NULL,
    topic       text NOT NULL,
    kafka_partition int NOT NULL,
    kafka_offset    bigint NOT NULL,
    received_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
-- 按天 × 事件类型的聚合（GMV = order.created 的 total_cents 之和）
CREATE TABLE analytics_svc.order_events_daily (
    day         date   NOT NULL,
    event_type  text   NOT NULL,
    events      bigint NOT NULL DEFAULT 0,
    amount_cents bigint NOT NULL DEFAULT 0,
    updated_at  timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (day, event_type)
);
GRANT USAGE ON SCHEMA analytics_svc TO analytics_svc;
GRANT SELECT, INSERT ON analytics_svc.inbox TO analytics_svc;
GRANT SELECT, INSERT, UPDATE ON analytics_svc.order_events_daily TO analytics_svc;
GRANT USAGE ON SCHEMA analytics_svc TO analyst_ro;
GRANT SELECT ON ALL TABLES IN SCHEMA analytics_svc TO analyst_ro;
