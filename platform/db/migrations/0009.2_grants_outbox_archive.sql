-- =============================================================================
-- 基线迁移 0009.2（冻结，勿改）：拆分自旧的 db/migrations/0009_grants_outbox_archive.sql
-- 归属：platform。内容：ops schema / v_inbox_status 给 order_svc
-- 全新库：迁移执行器按全局版本序（0009.1、0009.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
SET ROLE app_owner;
GRANT USAGE ON SCHEMA ops TO order_svc;
GRANT SELECT ON ops.v_inbox_status TO order_svc;
