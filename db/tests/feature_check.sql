-- =============================================================================
-- 数据库特性自检（scripts/db-check.sh 调用）。任何一项失败都会因 ON_ERROR_STOP 退出非 0。
-- 参考：uuidv7() https://www.postgresql.org/docs/current/functions-uuid.html
--       psql 元命令（\set \echo） https://www.postgresql.org/docs/current/app-psql.html
-- =============================================================================
\set ON_ERROR_STOP on
\echo '== 1. uuidv7 主键（版本号应为 7）'
SELECT uuid_extract_version(uuidv7()) AS version;

\echo '== 2. 向量相似商品（机械键盘 → 应优先返回鼠标/数据线）'
SELECT sku, round(distance::numeric, 4) AS cosine_distance FROM catalog.similar_products('019abb00-0000-7000-8000-000000000101', 3);

\echo '== 3. 坐标距离：杭州收货地址最近的仓库（应为 SH，约 160km）'
SELECT code, available, round((distance_m/1000)::numeric, 1) AS km
FROM inventory_svc.nearest_warehouses('019abb00-0000-7000-8000-000000000101', 120.1551, 30.2741, 3);

\echo '== 4. 存储函数 + 触发器 + 外键：预占 → 下单 → 非法状态流转被拒'
BEGIN;
SELECT warehouse_code, quantity FROM inventory_svc.reserve_stock('019abb00-0000-7000-8000-00000000f001',
    '[{"product_id":"019abb00-0000-7000-8000-000000000101","quantity":2}]', 120.1551, 30.2741);
SELECT order_svc.place_order('019abb00-0000-7000-8000-00000000f001', '019abb00-0000-7000-8000-000000000001',
    '[{"product_id":"019abb00-0000-7000-8000-000000000101","quantity":2,"unit_price_cents":39900}]',
    79800, 0, false, 120.1551, 30.2741, 'check-1');
SELECT event_type, status FROM order_svc.outbox WHERE aggregate_id = '019abb00-0000-7000-8000-00000000f001';
UPDATE order_svc.orders SET status = 'paid' WHERE id = '019abb00-0000-7000-8000-00000000f001';
SELECT from_status, to_status, tableoid::regclass AS partition FROM order_svc.order_status_history
WHERE order_id = '019abb00-0000-7000-8000-00000000f001' ORDER BY changed_at;
SAVEPOINT bad;
\set ON_ERROR_STOP off
UPDATE order_svc.orders SET status = 'created' WHERE id = '019abb00-0000-7000-8000-00000000f001';
\set ON_ERROR_STOP on
ROLLBACK TO SAVEPOINT bad;
\echo '== 5. 外键：引用不存在的商品应失败'
SAVEPOINT fk;
\set ON_ERROR_STOP off
INSERT INTO order_svc.order_items (order_id, product_id, quantity, unit_price_cents)
VALUES ('019abb00-0000-7000-8000-00000000f001', uuidv7(), 1, 100);
\set ON_ERROR_STOP on
ROLLBACK TO SAVEPOINT fk;
\echo '== 6. RLS：bff_reader 只能看到 app.customer_id 的订单'
SET LOCAL ROLE bff_reader;
SET LOCAL app.customer_id = '019abb00-0000-7000-8000-000000000002';
SELECT count(*) AS bob_sees FROM order_svc.v_order_summary;
SET LOCAL app.customer_id = '019abb00-0000-7000-8000-000000000001';
SELECT count(*) AS alice_sees FROM order_svc.v_order_summary;
RESET ROLE;
\echo '== 7. 列级权限：analyst_ro 读 email 应被拒'
SET LOCAL ROLE analyst_ro;
SELECT count(name) FROM catalog.customers;
SAVEPOINT col;
\set ON_ERROR_STOP off
SELECT email FROM catalog.customers LIMIT 1;
\set ON_ERROR_STOP on
ROLLBACK TO SAVEPOINT col;
RESET ROLE;
\echo '== 8. 物化视图 + 任务状态视图'
SELECT report.refresh_daily_sales();
SELECT * FROM report.mv_daily_sales;
SELECT source, status, messages FROM ops.v_outbox_status;
ROLLBACK;
\echo '== 9. 分区列表'
SELECT inhparent::regclass AS parent, inhrelid::regclass AS partition
FROM pg_inherits WHERE inhparent IN ('order_svc.order_status_history'::regclass, 'ops.outbox_archive'::regclass)
ORDER BY 1, 2;
\echo '== ALL CHECKS DONE'
