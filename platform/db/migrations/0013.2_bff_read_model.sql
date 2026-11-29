-- =============================================================================
-- 基线迁移 0013.2（冻结，勿改）：拆分自旧的 db/migrations/0013_bff_read_model.sql
-- 归属：platform。内容：bff_reader 读 catalog.customers 的列级授权
-- 全新库：迁移执行器按全局版本序（0013.1、0013.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
-- 列级授权：BFF 只需要客户的 id / 名称 / 等级（用于演示环境的“切换客户”），不暴露 email / 地址
--   https://www.postgresql.org/docs/current/sql-grant.html （column privileges）
GRANT USAGE ON SCHEMA catalog TO bff_reader;
GRANT SELECT (id, name, tier) ON catalog.customers TO bff_reader;
