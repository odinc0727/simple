-- =============================================================================
-- 0007 权限：最小权限 GRANT + 列级权限 + 函数执行权限
-- =============================================================================
-- GRANT：https://www.postgresql.org/docs/current/sql-grant.html
-- 权限总览：https://www.postgresql.org/docs/current/ddl-priv.html
-- 函数默认对 PUBLIC 有 EXECUTE 权限，这里先统一收回，再按需授予。
-- =============================================================================
SET ROLE app_owner;

REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA catalog, inventory_svc, order_svc, ops, report FROM PUBLIC;
REVOKE EXECUTE ON ALL PROCEDURES IN SCHEMA inventory_svc, ops FROM PUBLIC;

-- ---- order_svc ----
GRANT USAGE ON SCHEMA catalog, order_svc, ops TO order_svc;
GRANT SELECT ON catalog.products TO order_svc;
GRANT SELECT (id, tier) ON catalog.customers TO order_svc;          -- 只需要 id/tier
GRANT SELECT, INSERT, UPDATE ON order_svc.orders, order_svc.order_items, order_svc.outbox TO order_svc;
GRANT SELECT, INSERT ON order_svc.inbox TO order_svc;
GRANT INSERT ON order_svc.order_status_history TO order_svc;      -- 触发器以调用者身份写历史
GRANT SELECT ON order_svc.v_order_summary, ops.v_outbox_status, ops.v_job_latest TO order_svc;
GRANT EXECUTE ON FUNCTION order_svc.place_order(uuid, uuid, jsonb, bigint, bigint, boolean, double precision, double precision, text, jsonb, int) TO order_svc;
GRANT EXECUTE ON FUNCTION order_svc.tg_validate_status_transition(), order_svc.tg_log_status_history(), ops.tg_set_updated_at() TO order_svc;
GRANT SELECT, INSERT ON ops.jobs TO order_svc;
GRANT EXECUTE ON FUNCTION ops.record_job(text, text, timestamptz, int, text) TO order_svc;

-- ---- inventory_svc ----
GRANT USAGE ON SCHEMA catalog, inventory_svc, ops TO inventory_svc;
GRANT SELECT ON catalog.products TO inventory_svc;
GRANT SELECT ON inventory_svc.warehouses TO inventory_svc;
GRANT SELECT, UPDATE ON inventory_svc.stock TO inventory_svc;
GRANT SELECT, INSERT, UPDATE ON inventory_svc.reservations TO inventory_svc;
GRANT SELECT, INSERT ON inventory_svc.inbox TO inventory_svc;
GRANT EXECUTE ON FUNCTION inventory_svc.nearest_warehouses(uuid, double precision, double precision, int),
                          inventory_svc.reserve_stock(uuid, jsonb, double precision, double precision, interval),
                          inventory_svc.confirm_reservation(uuid),
                          inventory_svc.release_reservation(uuid, text),
                          ops.tg_set_updated_at(),
                          ops.record_job(text, text, timestamptz, int, text) TO inventory_svc;
GRANT EXECUTE ON PROCEDURE inventory_svc.release_expired_reservations(int, int) TO inventory_svc;
GRANT SELECT ON ops.v_stock_levels TO inventory_svc;
GRANT SELECT, INSERT ON ops.jobs TO inventory_svc;

-- ---- pricing_svc（只读商品；C++ 服务后续可直连读价格） ----
GRANT USAGE ON SCHEMA catalog TO pricing_svc;
GRANT SELECT (id, sku, price_cents, category, active) ON catalog.products TO pricing_svc;

-- ---- notification_svc ----
GRANT USAGE ON SCHEMA catalog, order_svc TO notification_svc;
GRANT SELECT (id, name, email) ON catalog.customers TO notification_svc;
GRANT SELECT ON order_svc.orders, order_svc.order_items TO notification_svc;

-- ---- bff_reader（受 RLS 约束） ----
GRANT USAGE ON SCHEMA catalog, order_svc TO bff_reader;
GRANT SELECT ON catalog.products TO bff_reader;
GRANT SELECT ON order_svc.orders, order_svc.order_items, order_svc.v_order_summary TO bff_reader;
GRANT EXECUTE ON FUNCTION catalog.similar_products(uuid, int) TO bff_reader;

-- ---- analyst_ro（只读，不含客户邮箱） ----
GRANT USAGE ON SCHEMA catalog, order_svc, inventory_svc, ops, report TO analyst_ro;
GRANT SELECT (id, name, tier, created_at) ON catalog.customers TO analyst_ro;   -- 列级：没有 email
GRANT SELECT ON catalog.products, order_svc.orders, order_svc.order_items, inventory_svc.stock,
                inventory_svc.warehouses, report.mv_daily_sales,
                ops.v_outbox_status, ops.v_inbox_status, ops.v_job_latest, ops.v_stock_levels, ops.jobs TO analyst_ro;
