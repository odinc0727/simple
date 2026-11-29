-- =============================================================================
-- 基线迁移 0008.2（冻结，勿改）：拆分自旧的 db/migrations/0008_seed_dev.sql
-- 归属：inventory。内容：仓库与库存种子数据
-- 全新库：迁移执行器按全局版本序（0008.1、0008.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
SET ROLE app_owner;

INSERT INTO inventory_svc.warehouses (id, code, name, location) VALUES
 ('019abb00-0000-7000-8000-000000000201', 'SH', '上海仓', ST_SetSRID(ST_MakePoint(121.4737, 31.2304), 4326)::geography),
 ('019abb00-0000-7000-8000-000000000202', 'BJ', '北京仓', ST_SetSRID(ST_MakePoint(116.4074, 39.9042), 4326)::geography),
 ('019abb00-0000-7000-8000-000000000203', 'SZ', '深圳仓', ST_SetSRID(ST_MakePoint(114.0579, 22.5431), 4326)::geography);

-- 每个商品在每个仓库 100000 件，压测时不会很快耗尽
INSERT INTO inventory_svc.stock (product_id, warehouse_id, on_hand)
SELECT p.id, w.id, 100000 FROM catalog.products p CROSS JOIN inventory_svc.warehouses w;
