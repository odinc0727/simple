-- =============================================================================
-- 0010 压测用客户（仅开发/压测环境）
-- =============================================================================
-- place_order 内置“每客户每分钟最多 30 单”的业务配额，压测需要足够多的客户分摊请求。
-- 这里生成 5000 个确定性的 UUIDv7 客户：019abb01-0000-7000-8000-<12 位十六进制序号>，
-- k6 脚本（loadtest/order.js）按同一规则随机构造 customer_id。
-- 坐标在上海周边随机分布（ST_MakePoint(经度, 纬度)）。
-- 参考：generate_series https://www.postgresql.org/docs/current/functions-srf.html
--       UUIDv7 https://www.rfc-editor.org/rfc/rfc9562#name-uuid-version-7
-- =============================================================================
SET ROLE app_owner;
INSERT INTO catalog.customers (id, email, name, home)
SELECT ('019abb01-0000-7000-8000-' || lpad(to_hex(n), 12, '0'))::uuid,
       format('load%s@example.com', n),
       format('Load User %s', n),
       ST_SetSRID(ST_MakePoint(121.0 + random(), 31.0 + random()), 4326)::geography
FROM generate_series(1, 5000) AS n;
