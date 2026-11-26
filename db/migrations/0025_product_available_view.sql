-- =============================================================================
-- 0025 商品可售库存按 product_id 汇总（BFF 商品读路径不再经 ops.v_stock_levels）
-- =============================================================================
-- BFF 的列表 / 搜索 / 详情 / 订单行商品每一行都带一个“可售库存”标量子查询。原写法：
--   (SELECT sum(v.available) FROM ops.v_stock_levels v WHERE v.sku = p.sku)
-- v_stock_levels 为了展示仓库编码，内部是 stock ⋈ products(按 sku) ⋈ warehouses：每个商品要再按 sku 查一次 products、
-- 每个库存行再查一次 warehouses 主键（真实数据平均每个商品 4–6 个仓），而汇总可售量根本不需要这两张表。
-- 证据（真实规模数据集 medium，2 万 SKU / 24 仓 / 8.8 万库存行）：
--   - b0 轮 pg_stat_statements：类目列表页 249 buffer/次、搜索 508 buffer/次（其中每页 20 个商品的库存子查询约 230）；
--   - 同一批 8 个类目首页（20 行）交替各跑 3 次的 EXPLAIN ANALYZE 中位数：
--       旧（v_stock_levels 按 sku）  0.272 ms、232 buffer
--       新（本视图按 product_id）    0.147 ms、100 buffer
--     全部 2 万个商品两种写法结果逐一比对：0 个不同（stock.warehouse_id 非空且有外键，内连接 warehouses 不会丢行）。
-- 原理：视图里 GROUP BY product_id，外层 WHERE product_id = 参数 会被下推进子查询（条件只涉及分组列），
--   直接走 stock (product_id, warehouse_id) 唯一索引。
--   https://www.postgresql.org/docs/19/queries-table-expressions.html#QUERIES-GROUP
--   https://www.postgresql.org/docs/19/rules-views.html
-- 权限：视图以属主（app_owner）权限访问 inventory_svc.stock，bff_reader 只拿到这个视图的 SELECT，看不到库存明细列。
-- =============================================================================
SET ROLE app_owner;

CREATE OR REPLACE VIEW ops.v_product_available AS
SELECT product_id, sum(on_hand - reserved) AS available
FROM inventory_svc.stock
GROUP BY product_id;
COMMENT ON VIEW ops.v_product_available IS '每个商品在所有仓库的可售量（on_hand - reserved），BFF 商品读路径使用，见 0025';

GRANT SELECT ON ops.v_product_available TO bff_reader, analyst_ro;
