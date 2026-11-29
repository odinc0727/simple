-- =============================================================================
-- 基线迁移 0014.3（冻结，勿改）：拆分自旧的 db/migrations/0014_kafka_outbox_analytics.sql
-- 归属：analytics。内容：analytics_svc schema 与读模型
-- 全新库：迁移执行器按全局版本序（0014.1、0014.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
CREATE SCHEMA IF NOT EXISTS analytics_svc AUTHORIZATION app_owner;
SET ROLE app_owner;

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
