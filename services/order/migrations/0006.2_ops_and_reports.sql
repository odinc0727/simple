-- =============================================================================
-- 基线迁移 0006.2（冻结，勿改）：拆分自旧的 db/migrations/0006_ops_and_reports.sql
-- 归属：order。内容：report.mv_daily_sales 与 outbox 归档（ops.outbox_archive / ops.archive_published_outbox）
-- 全新库：迁移执行器按全局版本序（0006.1、0006.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
SET ROLE app_owner;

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
