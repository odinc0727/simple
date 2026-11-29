-- =============================================================================
-- 基线迁移 0013.1（冻结，勿改）：拆分自旧的 db/migrations/0013_bff_read_model.sql
-- 归属：order。内容：order_svc.order_timeline（SECURITY DEFINER）
-- 全新库：迁移执行器按全局版本序（0013.1、0013.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
-- =============================================================================
-- 0013 BFF 只读模型（services/bff 使用 bff_reader 角色）
-- =============================================================================
-- 原则：bff_reader 只能读到“当前客户”的数据。客户身份由 BFF 在每个事务里通过
--   SELECT set_config('app.customer_id', $1, true)   -- is_local = true，事务结束即失效
-- 注入，配合 0005 中 orders 表的 RLS 策略 orders_bff_own 生效。
--   set_config：https://www.postgresql.org/docs/current/functions-admin.html#FUNCTIONS-ADMIN-SET
--   RLS：       https://www.postgresql.org/docs/current/ddl-rowsecurity.html
-- =============================================================================
SET ROLE app_owner;

-- 订单时间线：order_status_history 是分区表，不直接授权给 bff_reader；
-- 用 SECURITY DEFINER 函数按 app.customer_id 过滤后返回（函数内部显式校验归属）。
--   SECURITY DEFINER 注意事项（固定 search_path）：
--   https://www.postgresql.org/docs/current/sql-createfunction.html#SQL-CREATEFUNCTION-SECURITY
CREATE OR REPLACE FUNCTION order_svc.order_timeline(p_order_id uuid)
RETURNS TABLE (from_status text, to_status text, changed_at timestamptz, changed_by text)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT h.from_status, h.to_status, h.changed_at, h.changed_by
      FROM order_svc.order_status_history h
      JOIN order_svc.orders o ON o.id = h.order_id
     WHERE h.order_id = p_order_id
       AND o.customer_id = nullif(current_setting('app.customer_id', true), '')::uuid
     ORDER BY h.changed_at, h.id
$$;
REVOKE ALL ON FUNCTION order_svc.order_timeline(uuid) FROM PUBLIC;

RESET ROLE;
GRANT EXECUTE ON FUNCTION order_svc.order_timeline(uuid) TO bff_reader;
