-- =============================================================================
-- 0027（inventory）登记到平台维护注册表；库存水位视图收回 inventory_svc
-- requires: platform/0027_maintenance_registry
-- =============================================================================
-- - inbox 登记后由平台的 ops.inbox_status（任务状态）与 ops.run_retention（14 天清理）处理。
-- - 库存水位视图原来是 ops.v_stock_levels（平台视图直接读 inventory_svc，已在 platform/0027 删除），
--   现在由 inventory 自己提供：可以关联平台的参考数据 catalog.products（只读、允许依赖），但不被其他服务依赖。
-- - BFF 的商品可售量改为调用 inventory 的 GetAvailability gRPC（services/inventory/server.go），
--   直接按 stock (product_id, warehouse_id) 唯一索引汇总，不需要视图。
-- =============================================================================
SET ROLE app_owner;

SELECT ops.register_inbox('inventory_svc', 'inventory_svc.inbox');

CREATE OR REPLACE VIEW inventory_svc.v_stock_levels AS
SELECT p.sku, w.code AS warehouse, s.on_hand, s.reserved, s.on_hand - s.reserved AS available
FROM inventory_svc.stock s
JOIN catalog.products p ON p.id = s.product_id
JOIN inventory_svc.warehouses w ON w.id = s.warehouse_id;
COMMENT ON VIEW inventory_svc.v_stock_levels IS '库存水位（按 SKU × 仓库）；替代 ops.v_stock_levels，见 0027';
GRANT SELECT ON inventory_svc.v_stock_levels TO inventory_svc, analyst_ro;
