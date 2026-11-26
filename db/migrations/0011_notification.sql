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

-- 把新消费者加入任务状态视图（列保持不变，CREATE OR REPLACE 即可）
CREATE OR REPLACE VIEW ops.v_inbox_status AS
SELECT 'inventory_svc'::text AS consumer, event_type, count(*) AS total,
       count(*) FILTER (WHERE received_at > clock_timestamp() - interval '5 minutes') AS last_5m,
       max(received_at) AS last_received_at
FROM inventory_svc.inbox GROUP BY event_type
UNION ALL
SELECT 'order_svc', event_type, count(*),
       count(*) FILTER (WHERE received_at > clock_timestamp() - interval '5 minutes'),
       max(received_at)
FROM order_svc.inbox GROUP BY event_type
UNION ALL
SELECT 'notification_svc', event_type, count(*),
       count(*) FILTER (WHERE received_at > clock_timestamp() - interval '5 minutes'),
       max(received_at)
FROM notification_svc.inbox GROUP BY event_type;

GRANT USAGE ON SCHEMA notification_svc, ops TO notification_svc;
GRANT SELECT, INSERT ON notification_svc.notifications, notification_svc.inbox TO notification_svc;
GRANT SELECT ON ops.v_inbox_status TO notification_svc;
GRANT USAGE ON SCHEMA notification_svc TO analyst_ro;
GRANT SELECT ON notification_svc.notifications TO analyst_ro;
