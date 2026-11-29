-- =============================================================================
-- 基线迁移 0020.1（冻结，勿改）：拆分自旧的 db/migrations/0020_ops_views_index_driven.sql
-- 归属：payment。内容：payment_svc.outbox dead 部分索引
-- 全新库：迁移执行器按全局版本序（0020.1、0020.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
SET ROLE app_owner;
CREATE INDEX IF NOT EXISTS payment_outbox_dead_idx
    ON payment_svc.outbox (created_at) WHERE status = 'dead';
