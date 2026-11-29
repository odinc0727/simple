-- =============================================================================
-- 基线迁移 0011.1（冻结，勿改）：拆分自旧的 db/migrations/0011_notification.sql
-- 归属：notification。内容：notification_svc schema、表与授权
-- 全新库：迁移执行器按全局版本序（0011.1、0011.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
-- =============================================================================
-- 0011 notification_svc：通知记录 + inbox（Python notification 服务使用）
-- =============================================================================
-- 外键：notifications.customer_id → catalog.customers
-- 唯一约束 (order_id, template)：同一订单同一模板只通知一次（业务层幂等，和 inbox 双保险）
-- 参考：CREATE SCHEMA https://www.postgresql.org/docs/current/sql-createschema.html
--       唯一约束 https://www.postgresql.org/docs/current/ddl-constraints.html#DDL-CONSTRAINTS-UNIQUE-CONSTRAINTS
--       Inbox/幂等消费者模式 https://microservices.io/patterns/communication-style/idempotent-consumer.html
-- =============================================================================
-- 建 schema 需要数据库级 CREATE 权限，以迁移用户（超级用户）身份执行，属主仍为 app_owner
CREATE SCHEMA IF NOT EXISTS notification_svc AUTHORIZATION app_owner;
SET ROLE app_owner;

CREATE TABLE notification_svc.notifications (
    id          uuid PRIMARY KEY DEFAULT uuidv7(),
    order_id    uuid NOT NULL,
    customer_id uuid NOT NULL REFERENCES catalog.customers (id),
    channel     text NOT NULL CHECK (channel IN ('email','sms','push')),
    template    text NOT NULL,
    payload     jsonb NOT NULL,
    status      text NOT NULL DEFAULT 'sent' CHECK (status IN ('sent','failed')),
    created_at  timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (order_id, template)
);
-- 联合索引：按客户查询通知历史
CREATE INDEX notifications_customer_created_idx ON notification_svc.notifications (customer_id, created_at DESC);

CREATE TABLE notification_svc.inbox (
    event_id    uuid PRIMARY KEY,
    event_type  text NOT NULL,
    received_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

GRANT USAGE ON SCHEMA notification_svc TO notification_svc;
GRANT SELECT, INSERT ON notification_svc.notifications, notification_svc.inbox TO notification_svc;
GRANT USAGE ON SCHEMA notification_svc TO analyst_ro;
GRANT SELECT ON notification_svc.notifications TO analyst_ro;
