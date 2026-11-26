-- =============================================================================
-- 0015 监控专用登录角色 postgres_exporter（最小权限）
-- =============================================================================
-- 此前 postgres_exporter 以超级用户 postgres 连接。改为专用角色，只授予预定义角色 pg_monitor：
--   pg_monitor = pg_read_all_settings + pg_read_all_stats + pg_stat_scan_tables，
--   可读 pg_stat_activity（含其他会话的查询）、pg_stat_database、pg_stat_user_tables、pg_locks、复制状态、配置项，
--   但不能读取任何业务表数据。
--   预定义角色：https://www.postgresql.org/docs/current/predefined-roles.html
--   postgres_exporter 推荐的非超级用户配置：https://github.com/prometheus-community/postgres_exporter#running-as-non-superuser
-- 不在 SQL 中写密码：scripts/migrate.sh 在迁移完成后用 DB_PASSWORD_POSTGRES_EXPORTER（由 scripts/gen-secrets.py 生成）
--   执行 ALTER ROLE ... PASSWORD。未设置该变量时角色没有密码，无法通过密码认证登录。
-- =============================================================================
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'postgres_exporter') THEN
        CREATE ROLE postgres_exporter LOGIN CONNECTION LIMIT 5;
    END IF;
END
$$;
GRANT pg_monitor TO postgres_exporter;
-- 默认 search_path 下 exporter 只查询 pg_catalog 视图；显式限定，避免受 public 中同名对象影响
ALTER ROLE postgres_exporter SET search_path = pg_catalog;
