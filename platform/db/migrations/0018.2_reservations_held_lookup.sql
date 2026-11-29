-- =============================================================================
-- 基线迁移 0018.2（冻结，勿改）：拆分自旧的 db/migrations/0018_reservations_held_lookup.sql
-- 归属：platform。内容：catalog 种子表统计信息
-- 全新库：迁移执行器按全局版本序（0018.1、0018.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
SET ROLE app_owner;
-- 拆分自旧 0018 末尾的 ANALYZE（种子维度表从未被自动分析）
ANALYZE catalog.products, catalog.customers;
