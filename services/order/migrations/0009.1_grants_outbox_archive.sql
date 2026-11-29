-- =============================================================================
-- 基线迁移 0009.1（冻结，勿改）：拆分自旧的 db/migrations/0009_grants_outbox_archive.sql
-- 归属：order。内容：order 归档过程的授权
-- 全新库：迁移执行器按全局版本序（0009.1、0009.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
-- =============================================================================
-- 0009 补充授权：order 服务执行 outbox 归档存储过程
-- =============================================================================
-- ops.archive_published_outbox 以调用者身份（SECURITY INVOKER）执行，
-- 因此 order_svc 需要：删除已投递的 outbox 行、写入归档分区表、执行该过程。
-- 迁移规范：已发布的迁移文件不修改，新增权限一律通过新迁移追加。
-- 参考：GRANT https://www.postgresql.org/docs/current/sql-grant.html
--       SECURITY INVOKER / DEFINER https://www.postgresql.org/docs/current/sql-createprocedure.html
-- =============================================================================
SET ROLE app_owner;
GRANT DELETE ON order_svc.outbox TO order_svc;
GRANT INSERT ON ops.outbox_archive TO order_svc;
GRANT EXECUTE ON PROCEDURE ops.archive_published_outbox(interval, int) TO order_svc;
