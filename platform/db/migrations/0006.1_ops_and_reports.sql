-- =============================================================================
-- 基线迁移 0006.1（冻结，勿改）：拆分自旧的 db/migrations/0006_ops_and_reports.sql
-- 归属：platform。内容：运维视图（v_outbox_status / v_inbox_status / v_job_latest / v_stock_levels）
-- 全新库：迁移执行器按全局版本序（0006.1、0006.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
-- =============================================================================
-- 0006 运维视图（任务状态可观测）、报表物化视图、outbox 归档分区表
-- =============================================================================
-- 视图：https://www.postgresql.org/docs/current/sql-createview.html
-- 物化视图：https://www.postgresql.org/docs/current/rules-materializedviews.html
-- REFRESH ... CONCURRENTLY 需要唯一索引：https://www.postgresql.org/docs/current/sql-refreshmaterializedview.html
-- =============================================================================
SET ROLE app_owner;

-- Outbox 积压与投递状态（Grafana / /debug/outbox 都基于它）
CREATE VIEW ops.v_outbox_status AS
SELECT 'order_svc'::text                                     AS source,
       status,
       count(*)                                              AS messages,
       max(attempt_count)                                    AS max_attempts,
       min(created_at)                                       AS oldest_created_at,
       extract(epoch FROM clock_timestamp() - min(created_at))::bigint AS oldest_age_seconds
FROM order_svc.outbox
GROUP BY status;

-- 各消费者 Inbox 处理情况（最近 5 分钟吞吐 + 最后处理时间）
CREATE VIEW ops.v_inbox_status AS
SELECT 'inventory_svc'::text AS consumer, event_type, count(*) AS total,
       count(*) FILTER (WHERE received_at > clock_timestamp() - interval '5 minutes') AS last_5m,
       max(received_at) AS last_received_at
FROM inventory_svc.inbox GROUP BY event_type
UNION ALL
SELECT 'order_svc', event_type, count(*),
       count(*) FILTER (WHERE received_at > clock_timestamp() - interval '5 minutes'),
       max(received_at)
FROM order_svc.inbox GROUP BY event_type;

-- 每个任务最近一次运行
CREATE VIEW ops.v_job_latest AS
SELECT DISTINCT ON (job_name) job_name, status, started_at, finished_at, affected, detail
FROM ops.jobs
ORDER BY job_name, started_at DESC;

-- 库存水位视图
CREATE VIEW ops.v_stock_levels AS
SELECT p.sku, w.code AS warehouse, s.on_hand, s.reserved, s.on_hand - s.reserved AS available
FROM inventory_svc.stock s
JOIN catalog.products p ON p.id = s.product_id
JOIN inventory_svc.warehouses w ON w.id = s.warehouse_id;

