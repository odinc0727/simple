-- =============================================================================
-- 0028（order）契约收缩：删除被 0027 / gRPC 取代的旧对象与授权
-- =============================================================================
-- 扩展 / 收缩（https://martinfowler.com/bliki/ParallelChange.html）：
--   - BFF 不再直连 order_svc：订单列表 / 时间线改走 order 的 ListCustomerOrders / GetOrderTimeline gRPC。
--     收回 bff_reader 的全部授权，删除只为它存在的 RLS 策略 orders_bff_own 与 SECURITY DEFINER 函数 order_timeline。
--   - ops schema 里属于 order 的旧对象（ops.archive_published_outbox / _v2、ops.v_outbox_kafka_status）已由 0027 的
--     order_svc 同名对象取代。
--   - report.mv_daily_sales / report.refresh_daily_sales：没有任何服务读取（运营统计由 analytics 服务的
--     analytics_svc.order_events_daily 提供），删除。
-- 本仓库一次发布同时包含扩展与收缩；生产环境应把本文件放到下一次发布执行，见 docs/architecture.md。
-- =============================================================================
SET ROLE app_owner;

REVOKE EXECUTE ON FUNCTION order_svc.order_timeline(uuid) FROM bff_reader;
DROP FUNCTION IF EXISTS order_svc.order_timeline(uuid);
DROP POLICY IF EXISTS orders_bff_own ON order_svc.orders;
REVOKE SELECT ON order_svc.orders, order_svc.order_items, order_svc.v_order_summary FROM bff_reader;
REVOKE USAGE ON SCHEMA order_svc FROM bff_reader;

DROP PROCEDURE IF EXISTS ops.archive_published_outbox(interval, int);
DROP PROCEDURE IF EXISTS ops.archive_published_outbox_v2(interval, boolean, int);
DROP VIEW IF EXISTS ops.v_outbox_kafka_status;

DROP FUNCTION IF EXISTS report.refresh_daily_sales();
DROP MATERIALIZED VIEW IF EXISTS report.mv_daily_sales;
