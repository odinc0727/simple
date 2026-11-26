-- =============================================================================
-- 0008 开发环境种子数据（固定 UUIDv7，便于压测脚本与文档引用）
-- =============================================================================
-- 这些 UUID 都是合法的 v7（第 13 位为 7，variant 位为 8~b），时间戳取 2026-11-25。
-- 坐标：上海、北京、深圳仓（经度, 纬度，WGS84）。
-- 参考：UUIDv7 定义 https://www.rfc-editor.org/rfc/rfc9562#name-uuid-version-7
--       PostGIS ST_MakePoint https://postgis.net/docs/ST_MakePoint.html
--       pgvector https://github.com/pgvector/pgvector#readme
-- =============================================================================
SET ROLE app_owner;

INSERT INTO catalog.customers (id, email, name, tier, home) VALUES
 ('019abb00-0000-7000-8000-000000000001', 'alice@example.com', 'Alice', 'vip',    ST_SetSRID(ST_MakePoint(121.4737, 31.2304), 4326)::geography),
 ('019abb00-0000-7000-8000-000000000002', 'bob@example.com',   'Bob',   'normal', ST_SetSRID(ST_MakePoint(116.4074, 39.9042), 4326)::geography);

INSERT INTO catalog.products (id, sku, name, category, price_cents, embedding) VALUES
 ('019abb00-0000-7000-8000-000000000101', 'KB-001',  '机械键盘',     'peripheral', 39900, '[0.9,0.1,0.0,0.2,0.1,0.0,0.3,0.1]'),
 ('019abb00-0000-7000-8000-000000000102', 'MS-001',  '无线鼠标',     'peripheral', 12900, '[0.8,0.2,0.1,0.2,0.1,0.0,0.2,0.1]'),
 ('019abb00-0000-7000-8000-000000000103', 'MN-001',  '27寸显示器',   'display',    159900,'[0.2,0.9,0.1,0.0,0.3,0.1,0.0,0.2]'),
 ('019abb00-0000-7000-8000-000000000104', 'HD-001',  '降噪耳机',     'audio',      89900, '[0.1,0.2,0.9,0.1,0.0,0.3,0.1,0.0]'),
 ('019abb00-0000-7000-8000-000000000105', 'CB-001',  'USB-C 数据线', 'accessory',  3900,  '[0.6,0.1,0.1,0.8,0.0,0.0,0.1,0.1]');

INSERT INTO inventory_svc.warehouses (id, code, name, location) VALUES
 ('019abb00-0000-7000-8000-000000000201', 'SH', '上海仓', ST_SetSRID(ST_MakePoint(121.4737, 31.2304), 4326)::geography),
 ('019abb00-0000-7000-8000-000000000202', 'BJ', '北京仓', ST_SetSRID(ST_MakePoint(116.4074, 39.9042), 4326)::geography),
 ('019abb00-0000-7000-8000-000000000203', 'SZ', '深圳仓', ST_SetSRID(ST_MakePoint(114.0579, 22.5431), 4326)::geography);

-- 每个商品在每个仓库 100000 件，压测时不会很快耗尽
INSERT INTO inventory_svc.stock (product_id, warehouse_id, on_hand)
SELECT p.id, w.id, 100000 FROM catalog.products p CROSS JOIN inventory_svc.warehouses w;
