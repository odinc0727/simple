-- =============================================================================
-- 0028（platform）契约收缩：删除最后一个读服务表的平台对象、收回不再需要的授权
-- =============================================================================
-- 扩展 / 收缩（expand / contract）：先上线不再使用旧对象的代码，再删除旧对象。
--   https://martinfowler.com/bliki/ParallelChange.html
--   - ops.v_product_available（读 inventory_svc.stock）：BFF 改为调用 inventory 的 GetAvailability gRPC 之后不再使用。
--   - ops.run_retention 给 order_svc 的执行权：保留维护改由平台进程 platform/db/maintenance（maintenance_svc）执行。
-- 本仓库一次发布同时包含扩展与收缩（迁移 Job 先于新版本 Pod 运行）；滚动更新窗口内旧版本 BFF 的商品查询会失败，
-- 生产环境应把本文件放到下一次发布（新版本 BFF 全部就绪之后）再执行，见 docs/architecture.md。
-- =============================================================================
SET ROLE app_owner;
DROP VIEW IF EXISTS ops.v_product_available;
REVOKE EXECUTE ON PROCEDURE ops.run_retention(interval, interval, interval, int, int, jsonb) FROM order_svc;
