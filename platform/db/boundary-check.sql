-- =============================================================================
-- 服务边界检查（platform/db/test-migrations.sh 在全量迁移后的库上执行；每行输出一个违规，无输出 = 通过）
-- =============================================================================
-- 规则（docs/architecture.md#数据归属）：
--   服务 schema：inventory_svc / order_svc / notification_svc / payment_svc / analytics_svc，各属一个服务。
--   平台 schema：catalog（参考数据，只读发布）、ops（公共设施）、report、public。
--   1. 外键：只能指向本 schema 或 catalog。
--   2. 视图依赖（pg_depend）：服务 schema 的视图只能读本 schema 与平台 schema；平台视图不能读任何服务 schema。
--   3. 函数 / 过程正文：不能出现其他服务 schema 的名字（平台函数不能出现任何服务 schema；按注册表动态处理的除外，
--      它们只用 regclass，不写表名）。
--   4. 授权：服务登录角色只能拿到本服务 schema 与平台 schema 上的权限；没有自己 schema 的服务角色
--      （bff_reader / pricing_svc / recommendation_svc）只能拿到平台 schema 上的权限。
--      analyst_ro（只读分析）、postgres_exporter（监控）、maintenance_svc（平台维护）是平台角色，不受此限。
--   5. RLS 策略只能面向本服务角色与平台角色。
-- 系统目录：pg_depend https://www.postgresql.org/docs/current/catalog-pg-depend.html
--           aclexplode https://www.postgresql.org/docs/current/functions-info.html#FUNCTIONS-ACLITEM-OP-TABLE
-- =============================================================================
\set ON_ERROR_STOP on
WITH svc(nsp) AS (VALUES ('inventory_svc'), ('order_svc'), ('notification_svc'), ('payment_svc'), ('analytics_svc')),
     -- 服务登录角色 → 它的 schema（NULL：没有自己的 schema）
     svc_role(rolname, home) AS (VALUES ('inventory_svc', 'inventory_svc'), ('order_svc', 'order_svc'),
                                        ('notification_svc', 'notification_svc'), ('payment_svc', 'payment_svc'),
                                        ('analytics_svc', 'analytics_svc'), ('bff_reader', NULL),
                                        ('pricing_svc', NULL), ('recommendation_svc', NULL)),
     platform(nsp) AS (VALUES ('catalog'), ('ops'), ('report'), ('public'), ('pg_catalog')),
     ext_objs AS (SELECT objid FROM pg_depend WHERE deptype = 'e'),
-- 1. 外键
fk AS (
    SELECT format('FK      %s.%s -> %s.%s (%s)', sn.nspname, sc.relname, tn.nspname, tc.relname, con.conname) AS v
      FROM pg_constraint con
      JOIN pg_class sc ON sc.oid = con.conrelid JOIN pg_namespace sn ON sn.oid = sc.relnamespace
      JOIN pg_class tc ON tc.oid = con.confrelid JOIN pg_namespace tn ON tn.oid = tc.relnamespace
     WHERE con.contype = 'f' AND sn.nspname <> tn.nspname AND tn.nspname <> 'catalog'
),
-- 2. 视图 / 物化视图依赖
viewdep AS (
    SELECT DISTINCT format('VIEW    %s.%s reads %s.%s', vn.nspname, v.relname, rn.nspname, r.relname) AS v
      FROM pg_depend d
      JOIN pg_rewrite rw ON d.classid = 'pg_rewrite'::regclass AND d.objid = rw.oid
      JOIN pg_class v ON v.oid = rw.ev_class JOIN pg_namespace vn ON vn.oid = v.relnamespace
      JOIN pg_class r ON d.refclassid = 'pg_class'::regclass AND d.refobjid = r.oid JOIN pg_namespace rn ON rn.oid = r.relnamespace
     WHERE r.oid <> v.oid AND vn.nspname <> rn.nspname
       AND rn.nspname IN (SELECT nsp FROM svc)                      -- 读了某个服务 schema …
       AND vn.nspname NOT IN (SELECT nsp FROM svc WHERE nsp = rn.nspname)   -- … 而自己不在该 schema
),
-- 3. 函数正文
fntext AS (
    SELECT format('FUNC    %s.%s() mentions %s', n.nspname, p.proname, s.nsp) AS v
      FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
      CROSS JOIN svc s
     WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname <> s.nsp
       AND p.oid NOT IN (SELECT objid FROM ext_objs)
       AND p.prosrc ~ ('\m' || s.nsp || '\.')
),
-- 4. 授权（表 / 视图 / 序列、列、函数、schema）
acl AS (
    SELECT n.nspname, c.relname AS obj, (aclexplode(c.relacl)).grantee AS grantee, (aclexplode(c.relacl)).privilege_type AS priv
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relacl IS NOT NULL
    UNION ALL
    SELECT n.nspname, c.relname || '.' || a.attname, (aclexplode(a.attacl)).grantee, (aclexplode(a.attacl)).privilege_type
      FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE a.attacl IS NOT NULL
    UNION ALL
    SELECT n.nspname, p.proname || '()', (aclexplode(p.proacl)).grantee, (aclexplode(p.proacl)).privilege_type
      FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE p.proacl IS NOT NULL
    UNION ALL
    SELECT n.nspname, '(schema)', (aclexplode(n.nspacl)).grantee, (aclexplode(n.nspacl)).privilege_type
      FROM pg_namespace n WHERE n.nspacl IS NOT NULL
),
grants AS (
    SELECT DISTINCT format('GRANT   %s on %s.%s to %s', a.priv, a.nspname, a.obj, sr.rolname) AS v
      FROM acl a
      JOIN pg_roles r ON r.oid = a.grantee
      JOIN svc_role sr ON sr.rolname = r.rolname
     WHERE a.nspname IN (SELECT nsp FROM svc) AND a.nspname IS DISTINCT FROM sr.home
),
-- 5. RLS 策略
policies AS (
    SELECT format('POLICY  %s on %s.%s targets %s', pol.polname, n.nspname, c.relname, sr.rolname) AS v
      FROM pg_policy pol
      JOIN pg_class c ON c.oid = pol.polrelid JOIN pg_namespace n ON n.oid = c.relnamespace
      CROSS JOIN LATERAL unnest(pol.polroles) AS pr(oid)
      JOIN pg_roles r ON r.oid = pr.oid
      JOIN svc_role sr ON sr.rolname = r.rolname
     WHERE n.nspname IS DISTINCT FROM sr.home
)
SELECT v FROM fk UNION ALL SELECT v FROM viewdep UNION ALL SELECT v FROM fntext
UNION ALL SELECT v FROM grants UNION ALL SELECT v FROM policies
ORDER BY 1;
