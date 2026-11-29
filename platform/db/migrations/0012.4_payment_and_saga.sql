-- =============================================================================
-- 基线迁移 0012.4（冻结，勿改）：拆分自旧的 db/migrations/0012_payment_and_saga.sql
-- 归属：platform。内容：v_outbox_status 加入 payment_svc；recommendation / bff_reader 的平台授权
-- 全新库：迁移执行器按全局版本序（0012.1、0012.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
SET ROLE app_owner;

-- 运维视图：加入 payment_svc 的 outbox
CREATE OR REPLACE VIEW ops.v_outbox_status AS
SELECT 'order_svc'::text AS source, status, count(*) AS messages, max(attempt_count) AS max_attempts,
       min(created_at) AS oldest_created_at,
       extract(epoch FROM clock_timestamp() - min(created_at))::bigint AS oldest_age_seconds
FROM order_svc.outbox GROUP BY status
UNION ALL
SELECT 'payment_svc', status, count(*), max(attempt_count), min(created_at),
       extract(epoch FROM clock_timestamp() - min(created_at))::bigint
FROM payment_svc.outbox GROUP BY status;

GRANT USAGE ON SCHEMA catalog TO recommendation_svc;
GRANT SELECT (id, sku, name, active, embedding) ON catalog.products TO recommendation_svc;
GRANT EXECUTE ON FUNCTION catalog.similar_products(uuid, int) TO recommendation_svc;

-- BFF：读取任务状态视图（运维面板）与通知记录（RLS 之外的只读运维数据）
GRANT USAGE ON SCHEMA ops TO bff_reader;
GRANT SELECT ON ops.v_outbox_status, ops.v_inbox_status, ops.v_job_latest, ops.v_stock_levels TO bff_reader;
