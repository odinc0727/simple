-- =============================================================================
-- 0027（order）把 order 自己的对象收回 order_svc、登记到平台维护注册表、为 BFF 的读接口改走 gRPC 做准备
-- -- requires 声明：下一行由迁移执行器检查（平台注册表必须先就绪）
-- requires: platform/0027_maintenance_registry
-- =============================================================================
-- 1) outbox 归档表 ops.outbox_archive（及其各月分区）移到 order_svc.outbox_archive：
--    ALTER TABLE ... SET SCHEMA 只移动父表，分区是独立的表，需要逐个移动；分区名 <父表名>_pYYYYMM 保持不变，
--    ops.ensure_monthly_partitions 按父表所在 schema 找分区，移动后继续工作。
--    https://www.postgresql.org/docs/current/sql-altertable.html （SET SCHEMA）
-- 2) 归档过程 order_svc.archive_published_outbox（替代 ops.archive_published_outbox_v2，旧过程在 0028 删除）
-- 3) Kafka 积压视图 order_svc.v_outbox_kafka_status（替代 ops.v_outbox_kafka_status，旧视图在 0028 删除）
-- 4) GetOrderTimeline / ListCustomerOrders 由 order 服务自己查询：order_svc 需要读状态历史
-- 5) 登记 outbox / inbox / 分区表到平台注册表（平台的状态视图与保留维护据此工作）
-- 6) notification_svc 从不读订单（只用事件里的数据），收回 0007 的授权；RLS 策略中去掉它
-- =============================================================================
SET ROLE app_owner;

-- ---- 1) 归档表移回 order_svc ----
DO $$
DECLARE r record;
BEGIN
    IF to_regclass('ops.outbox_archive') IS NOT NULL THEN
        FOR r IN SELECT c.relname FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
                  WHERE i.inhparent = 'ops.outbox_archive'::regclass LOOP
            EXECUTE format('ALTER TABLE ops.%I SET SCHEMA order_svc', r.relname);
        END LOOP;
        ALTER TABLE ops.outbox_archive SET SCHEMA order_svc;
    END IF;
END
$$;
COMMENT ON TABLE order_svc.outbox_archive IS '已投递的 order_svc.outbox 行（order 服务的归档任务搬入，按月分区，平台维护按注册表删除过期分区）';

-- ---- 2) 归档过程（与 0017 的 ops.archive_published_outbox_v2 相同，只换了目标表）----
CREATE OR REPLACE PROCEDURE order_svc.archive_published_outbox(
    p_older_than    interval DEFAULT interval '1 day',
    p_require_kafka boolean  DEFAULT true,
    INOUT p_moved   int      DEFAULT 0)
LANGUAGE plpgsql AS $$
BEGIN
    WITH moved AS (
        DELETE FROM order_svc.outbox
        WHERE status = 'published' AND published_at < now() - p_older_than   -- now()：STABLE，可走 outbox_published_at_idx
          AND (NOT p_require_kafka OR kafka_published_at IS NOT NULL)
        RETURNING *
    )
    INSERT INTO order_svc.outbox_archive SELECT * FROM moved;
    GET DIAGNOSTICS p_moved = ROW_COUNT;
END
$$;
REVOKE EXECUTE ON PROCEDURE order_svc.archive_published_outbox(interval, boolean, int) FROM PUBLIC;
GRANT EXECUTE ON PROCEDURE order_svc.archive_published_outbox(interval, boolean, int) TO order_svc;

-- ---- 3) Kafka 积压视图 ----
CREATE OR REPLACE VIEW order_svc.v_outbox_kafka_status AS
SELECT count(*)                                                        AS pending,
       min(created_at)                                                 AS oldest_created_at,
       coalesce(extract(epoch FROM clock_timestamp() - min(created_at)), 0)::bigint AS oldest_age_seconds
FROM order_svc.outbox
WHERE kafka_published_at IS NULL;
GRANT SELECT ON order_svc.v_outbox_kafka_status TO order_svc;

-- ---- 4) 订单读接口 ----
GRANT SELECT ON order_svc.order_status_history TO order_svc;

-- ---- 5) 登记到平台注册表 ----
-- outbox 不登记 archive：order 自己按 Kafka 是否启用决定能否归档（见 services/order/relay.go）
SELECT ops.register_outbox('order_svc', 'order_svc.outbox');
SELECT ops.register_inbox('order_svc', 'order_svc.inbox');
SELECT ops.register_partitioned('order_svc.order_status_history', 3, NULL);   -- 状态历史永久保留
SELECT ops.register_partitioned('order_svc.outbox_archive', 3, 3);            -- 归档保留 3 个整月

-- ---- 6) 收回 notification_svc 的读订单权限 ----
REVOKE SELECT ON order_svc.orders, order_svc.order_items FROM notification_svc;
REVOKE USAGE ON SCHEMA order_svc FROM notification_svc;
ALTER POLICY orders_service_all ON order_svc.orders TO order_svc, analyst_ro;
