-- =============================================================================
-- 基线迁移 0001.2（冻结，勿改）：拆分自旧的 db/migrations/0001_extensions_and_roles.sql
-- 归属：inventory。内容：inventory_svc schema
-- 全新库：迁移执行器按全局版本序（0001.1、0001.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
-- 业务 schema：每个服务一个，属主统一为 app_owner
CREATE SCHEMA IF NOT EXISTS inventory_svc AUTHORIZATION app_owner;  -- 仓库 / 库存 / 预占
