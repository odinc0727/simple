-- =============================================================================
-- 0001 扩展与角色
-- =============================================================================
-- 扩展：
--   postgis             坐标/距离：https://postgis.net/docs/
--   vector (pgvector)   向量检索：https://github.com/pgvector/pgvector
--   pg_stat_statements  SQL 统计：https://www.postgresql.org/docs/current/pgstatstatements.html
--   btree_gist          让 GiST 索引支持普通标量（排他约束常用）：https://www.postgresql.org/docs/current/btree-gist.html
--
-- 角色设计（最小权限，https://www.postgresql.org/docs/current/user-manag.html）：
--   app_owner         所有业务对象的属主（NOLOGIN），迁移以它的身份建对象
--   order_svc         order 服务登录角色
--   inventory_svc     inventory 服务登录角色
--   pricing_svc       计价服务（只读商品）
--   notification_svc  通知服务（读订单、写自己的 inbox）
--   bff_reader        BFF 只读角色，受 RLS 约束，只能看到当前客户的订单
--   analyst_ro        分析只读角色，看不到客户邮箱等敏感列（列级 GRANT）
-- 开发环境密码与角色名相同（仅限本地 compose），生产必须改为 Secret 注入。
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION IF NOT EXISTS btree_gist;

DO $$
DECLARE
    r text;
BEGIN
    -- 属主角色：不能登录
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'app_owner') THEN
        CREATE ROLE app_owner NOLOGIN;
    END IF;
    -- 服务登录角色：仅本地开发用的密码
    FOREACH r IN ARRAY ARRAY['order_svc','inventory_svc','pricing_svc','notification_svc','bff_reader','analyst_ro'] LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('CREATE ROLE %I LOGIN PASSWORD %L', r, r);
        END IF;
    END LOOP;
END
$$;

-- 新建数据库对象默认不对 PUBLIC 开放（PG15+ public schema 已默认收紧，这里显式再声明一次）
REVOKE CREATE ON SCHEMA public FROM PUBLIC;

-- 业务 schema：每个服务一个，属主统一为 app_owner
CREATE SCHEMA IF NOT EXISTS catalog       AUTHORIZATION app_owner;  -- 商品 / 客户
CREATE SCHEMA IF NOT EXISTS inventory_svc AUTHORIZATION app_owner;  -- 仓库 / 库存 / 预占
CREATE SCHEMA IF NOT EXISTS order_svc     AUTHORIZATION app_owner;  -- 订单 / outbox
CREATE SCHEMA IF NOT EXISTS ops           AUTHORIZATION app_owner;  -- 运维：任务状态视图、公共函数
CREATE SCHEMA IF NOT EXISTS report        AUTHORIZATION app_owner;  -- 报表：物化视图

-- 让后续 DDL 都以 app_owner 身份创建（迁移在同一会话中按文件执行，见 scripts/migrate.sh）
-- 注：SET ROLE 只在当前会话生效，因此每个迁移文件开头都会再设置一次。
