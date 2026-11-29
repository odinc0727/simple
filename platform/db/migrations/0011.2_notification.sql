-- =============================================================================
-- 基线迁移 0011.2（冻结，勿改）：拆分自旧的 db/migrations/0011_notification.sql
-- 归属：platform。内容：v_inbox_status 加入 notification_svc.inbox
-- 全新库：迁移执行器按全局版本序（0011.1、0011.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
SET ROLE app_owner;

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

GRANT USAGE ON SCHEMA ops TO notification_svc;
GRANT SELECT ON ops.v_inbox_status TO notification_svc;
