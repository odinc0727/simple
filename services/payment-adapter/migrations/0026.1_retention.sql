-- =============================================================================
-- 基线迁移 0026.1（冻结，勿改）：拆分自旧的 db/migrations/0026_retention.sql
-- 归属：payment。内容：ops.payment_outbox_archive 与 published_at 索引
-- 全新库：迁移执行器按全局版本序（0026.1、0026.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
SET ROLE app_owner;

-- ---- payment outbox 归档表：与 ops.outbox_archive 相同的按月 RANGE 分区 ----
CREATE TABLE ops.payment_outbox_archive (
    LIKE payment_svc.outbox INCLUDING DEFAULTS INCLUDING CONSTRAINTS
) PARTITION BY RANGE (created_at);
ALTER TABLE ops.payment_outbox_archive ADD PRIMARY KEY (id, created_at);
CREATE TABLE ops.payment_outbox_archive_default PARTITION OF ops.payment_outbox_archive DEFAULT;
SELECT ops.ensure_monthly_partitions('ops.payment_outbox_archive', 1, 3);
COMMENT ON TABLE ops.payment_outbox_archive IS '已投递的 payment_svc.outbox 行（ops.run_retention 搬入，按月分区，整月 DROP 做保留）';

-- ---- 支撑索引 ----
-- payment 归档按 published_at 找“已投递且超过保留期”的行（与 order 的 outbox_published_at_idx 对应，0017）
CREATE INDEX IF NOT EXISTS payment_outbox_published_at_idx
    ON payment_svc.outbox (published_at) WHERE status = 'published';
