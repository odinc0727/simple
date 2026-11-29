-- =============================================================================
-- 基线迁移 0026.2（冻结，勿改）：拆分自旧的 db/migrations/0026_retention.sql
-- 归属：analytics。内容：analytics_svc.inbox (event_type, received_at) 索引
-- 全新库：迁移执行器按全局版本序（0026.1、0026.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
SET ROLE app_owner;
-- analytics_svc.inbox 原来只有主键；其余三张 inbox 已有 (event_type, received_at) 索引（0004、0020），
--   清理时 WHERE 只有 received_at，靠 PG18+ 的 B-tree 跳跃扫描（event_type 只有几个取值）走索引。
CREATE INDEX IF NOT EXISTS analytics_inbox_type_received_idx
    ON analytics_svc.inbox (event_type, received_at);
