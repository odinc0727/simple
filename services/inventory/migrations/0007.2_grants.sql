-- =============================================================================
-- 基线迁移 0007.2（冻结，勿改）：拆分自旧的 db/migrations/0007_grants.sql
-- 归属：inventory。内容：inventory_svc 对象上的授权
-- 全新库：迁移执行器按全局版本序（0007.1、0007.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
SET ROLE app_owner;
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA inventory_svc FROM PUBLIC;
REVOKE EXECUTE ON ALL PROCEDURES IN SCHEMA inventory_svc FROM PUBLIC;

GRANT USAGE ON SCHEMA inventory_svc TO inventory_svc;
GRANT SELECT ON inventory_svc.warehouses TO inventory_svc;
GRANT SELECT, UPDATE ON inventory_svc.stock TO inventory_svc;
GRANT SELECT, INSERT, UPDATE ON inventory_svc.reservations TO inventory_svc;
GRANT SELECT, INSERT ON inventory_svc.inbox TO inventory_svc;
GRANT EXECUTE ON FUNCTION inventory_svc.nearest_warehouses(uuid, double precision, double precision, int),
                          inventory_svc.reserve_stock(uuid, jsonb, double precision, double precision, interval),
                          inventory_svc.confirm_reservation(uuid),
                          inventory_svc.release_reservation(uuid, text) TO inventory_svc;
GRANT EXECUTE ON PROCEDURE inventory_svc.release_expired_reservations(int, int) TO inventory_svc;

GRANT USAGE ON SCHEMA inventory_svc TO analyst_ro;
GRANT SELECT ON inventory_svc.stock, inventory_svc.warehouses TO analyst_ro;
