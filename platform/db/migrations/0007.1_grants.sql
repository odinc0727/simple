-- =============================================================================
-- 基线迁移 0007.1（冻结，勿改）：拆分自旧的 db/migrations/0007_grants.sql
-- 归属：platform。内容：平台对象上的授权（catalog、ops、report 函数收回 PUBLIC）
-- 全新库：迁移执行器按全局版本序（0007.1、0007.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
-- =============================================================================
-- 0007 权限：最小权限 GRANT + 列级权限 + 函数执行权限
-- =============================================================================
-- GRANT：https://www.postgresql.org/docs/current/sql-grant.html
-- 权限总览：https://www.postgresql.org/docs/current/ddl-priv.html
-- 函数默认对 PUBLIC 有 EXECUTE 权限，这里先统一收回，再按需授予。
-- =============================================================================
SET ROLE app_owner;
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA catalog, ops, report FROM PUBLIC;
REVOKE EXECUTE ON ALL PROCEDURES IN SCHEMA ops FROM PUBLIC;

-- ---- order_svc：平台对象（catalog 参考数据、ops 公共设施）----
GRANT USAGE ON SCHEMA catalog, ops TO order_svc;
GRANT SELECT ON catalog.products TO order_svc;
GRANT SELECT (id, tier) ON catalog.customers TO order_svc;          -- 只需要 id/tier
GRANT SELECT ON ops.v_outbox_status, ops.v_job_latest TO order_svc;
GRANT EXECUTE ON FUNCTION ops.tg_set_updated_at() TO order_svc;
GRANT SELECT, INSERT ON ops.jobs TO order_svc;
GRANT EXECUTE ON FUNCTION ops.record_job(text, text, timestamptz, int, text) TO order_svc;

-- ---- inventory_svc ----
GRANT USAGE ON SCHEMA catalog, ops TO inventory_svc;
GRANT SELECT ON catalog.products TO inventory_svc;
GRANT EXECUTE ON FUNCTION ops.tg_set_updated_at(),
                          ops.record_job(text, text, timestamptz, int, text) TO inventory_svc;
GRANT SELECT ON ops.v_stock_levels TO inventory_svc;
GRANT SELECT, INSERT ON ops.jobs TO inventory_svc;

-- ---- pricing_svc（只读商品；C++ 服务后续可直连读价格） ----
GRANT USAGE ON SCHEMA catalog TO pricing_svc;
GRANT SELECT (id, sku, price_cents, category, active) ON catalog.products TO pricing_svc;

-- ---- notification_svc ----
GRANT USAGE ON SCHEMA catalog TO notification_svc;
GRANT SELECT (id, name, email) ON catalog.customers TO notification_svc;

-- ---- bff_reader ----
GRANT USAGE ON SCHEMA catalog TO bff_reader;
GRANT SELECT ON catalog.products TO bff_reader;
GRANT EXECUTE ON FUNCTION catalog.similar_products(uuid, int) TO bff_reader;

-- ---- analyst_ro（只读，不含客户邮箱） ----
GRANT USAGE ON SCHEMA catalog, ops, report TO analyst_ro;
GRANT SELECT (id, name, tier, created_at) ON catalog.customers TO analyst_ro;   -- 列级：没有 email
GRANT SELECT ON catalog.products,
                ops.v_outbox_status, ops.v_inbox_status, ops.v_job_latest, ops.v_stock_levels, ops.jobs TO analyst_ro;
