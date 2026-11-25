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

-- 日销售物化视图（按天 + 类目）
CREATE MATERIALIZED VIEW report.mv_daily_sales AS
SELECT date_trunc('day', o.created_at)::date AS day,
       p.category,
       count(DISTINCT o.id)                  AS orders,
       sum(i.quantity)                       AS units,
       sum(i.quantity * i.unit_price_cents)  AS gross_cents
FROM order_svc.orders o
JOIN order_svc.order_items i ON i.order_id = o.id
JOIN catalog.products p ON p.id = i.product_id
WHERE o.status <> 'cancelled'
GROUP BY 1, 2
WITH NO DATA;
CREATE UNIQUE INDEX mv_daily_sales_pk ON report.mv_daily_sales (day, category);

-- 刷新报表（首次必须非并发刷新，之后可 CONCURRENTLY 不阻塞读）
CREATE OR REPLACE FUNCTION report.refresh_daily_sales() RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    IF (SELECT ispopulated FROM pg_matviews WHERE schemaname = 'report' AND matviewname = 'mv_daily_sales') THEN
        REFRESH MATERIALIZED VIEW CONCURRENTLY report.mv_daily_sales;
    ELSE
        REFRESH MATERIALIZED VIEW report.mv_daily_sales;
    END IF;
END
$$;

-- 已投递 outbox 归档：按月分区，便于整月 DETACH / DROP 做数据保留
CREATE TABLE ops.outbox_archive (
    LIKE order_svc.outbox INCLUDING DEFAULTS INCLUDING CONSTRAINTS
) PARTITION BY RANGE (created_at);
ALTER TABLE ops.outbox_archive ADD PRIMARY KEY (id, created_at);
CREATE TABLE ops.outbox_archive_default PARTITION OF ops.outbox_archive DEFAULT;
SELECT ops.ensure_monthly_partitions('ops.outbox_archive', 1, 3);

-- 存储过程：把 N 之前已投递的 outbox 行搬到归档表（同一事务内 DELETE ... RETURNING + INSERT）
CREATE OR REPLACE PROCEDURE ops.archive_published_outbox(p_older_than interval DEFAULT interval '1 day', INOUT p_moved int DEFAULT 0)
LANGUAGE plpgsql AS $$
BEGIN
    WITH moved AS (
        DELETE FROM order_svc.outbox
        WHERE status = 'published' AND published_at < clock_timestamp() - p_older_than
        RETURNING *
    )
    INSERT INTO ops.outbox_archive SELECT * FROM moved;
    GET DIAGNOSTICS p_moved = ROW_COUNT;
END
$$;
