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
GRANT USAGE ON SCHEMA ops TO order_svc;
GRANT INSERT ON ops.outbox_archive TO order_svc;
GRANT EXECUTE ON PROCEDURE ops.archive_published_outbox(interval, int) TO order_svc;
GRANT SELECT ON ops.v_inbox_status TO order_svc;
