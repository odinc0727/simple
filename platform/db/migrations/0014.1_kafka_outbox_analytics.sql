-- =============================================================================
-- 基线迁移 0014.1（冻结，勿改）：拆分自旧的 db/migrations/0014_kafka_outbox_analytics.sql
-- 归属：platform。内容：登录角色 analytics_svc
-- 全新库：迁移执行器按全局版本序（0014.1、0014.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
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
