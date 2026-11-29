-- =============================================================================
-- 基线迁移 0007.3（冻结，勿改）：拆分自旧的 db/migrations/0007_grants.sql
-- 归属：order。内容：order_svc 对象（及其拥有的 report.mv_daily_sales）上的授权
-- 全新库：迁移执行器按全局版本序（0007.1、0007.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
SET ROLE app_owner;
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA order_svc FROM PUBLIC;

GRANT USAGE ON SCHEMA order_svc TO order_svc;
GRANT SELECT, INSERT, UPDATE ON order_svc.orders, order_svc.order_items, order_svc.outbox TO order_svc;
GRANT SELECT, INSERT ON order_svc.inbox TO order_svc;
GRANT INSERT ON order_svc.order_status_history TO order_svc;      -- 触发器以调用者身份写历史
GRANT SELECT ON order_svc.v_order_summary TO order_svc;
GRANT EXECUTE ON FUNCTION order_svc.place_order(uuid, uuid, jsonb, bigint, bigint, boolean, double precision, double precision, text, jsonb, int) TO order_svc;
GRANT EXECUTE ON FUNCTION order_svc.tg_validate_status_transition(), order_svc.tg_log_status_history() TO order_svc;

GRANT USAGE ON SCHEMA order_svc TO notification_svc;
GRANT SELECT ON order_svc.orders, order_svc.order_items TO notification_svc;

GRANT USAGE ON SCHEMA order_svc TO bff_reader;
GRANT SELECT ON order_svc.orders, order_svc.order_items, order_svc.v_order_summary TO bff_reader;

GRANT USAGE ON SCHEMA order_svc TO analyst_ro;
GRANT SELECT ON order_svc.orders, order_svc.order_items, report.mv_daily_sales TO analyst_ro;
