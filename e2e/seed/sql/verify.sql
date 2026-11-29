-- =============================================================================
-- 数据集加载后的一致性校验（e2e/seed/seed-load.sh 调用；任何一项不为 0 即失败）
-- 加载时 session_replication_role = replica 跳过了外键触发器，所以这里必须把每条外键关系都查一遍。
--   外键：https://www.postgresql.org/docs/19/ddl-constraints.html#DDL-CONSTRAINTS-FK
--   session_replication_role：https://www.postgresql.org/docs/19/runtime-config-client.html#GUC-SESSION-REPLICATION-ROLE
-- =============================================================================
\set ON_ERROR_STOP on
SELECT 'fk products.category'        AS check_name, count(*) AS bad FROM catalog.products p WHERE NOT EXISTS (SELECT 1 FROM catalog.categories c WHERE c.code = p.category)
UNION ALL SELECT 'fk orders.customer',        count(*) FROM order_svc.orders o WHERE NOT EXISTS (SELECT 1 FROM catalog.customers c WHERE c.id = o.customer_id)
UNION ALL SELECT 'fk order_items.order',      count(*) FROM order_svc.order_items i WHERE NOT EXISTS (SELECT 1 FROM order_svc.orders o WHERE o.id = i.order_id)
UNION ALL SELECT 'fk order_items.product',    count(*) FROM order_svc.order_items i WHERE NOT EXISTS (SELECT 1 FROM catalog.products p WHERE p.id = i.product_id)
UNION ALL SELECT 'fk stock.product',          count(*) FROM inventory_svc.stock s WHERE NOT EXISTS (SELECT 1 FROM catalog.products p WHERE p.id = s.product_id)
UNION ALL SELECT 'fk stock.warehouse',        count(*) FROM inventory_svc.stock s WHERE NOT EXISTS (SELECT 1 FROM inventory_svc.warehouses w WHERE w.id = s.warehouse_id)
UNION ALL SELECT 'fk reservations.stock',     count(*) FROM inventory_svc.reservations r WHERE NOT EXISTS (SELECT 1 FROM inventory_svc.stock s WHERE s.product_id = r.product_id AND s.warehouse_id = r.warehouse_id)
UNION ALL SELECT 'fk notifications.customer', count(*) FROM notification_svc.notifications n WHERE NOT EXISTS (SELECT 1 FROM catalog.customers c WHERE c.id = n.customer_id)
-- 跨服务引用（无外键，但业务上必须对得上）
-- 只检查仍占着库存的预占（held / confirmed）：下单时先预占库存、再写订单，写订单失败（例如客户不存在触发外键错误）时
--   order 服务会立即把预占改成 released（补偿），这样的 released / expired 预占没有对应订单是正常的。
--   在 K8S 上先手工下过失败的单、再加载数据集时实测遇到 3 条这样的记录（2026-11-27）。
UNION ALL SELECT 'reservation→order',         count(*) FROM inventory_svc.reservations r WHERE r.status IN ('held','confirmed') AND NOT EXISTS (SELECT 1 FROM order_svc.orders o WHERE o.id = r.order_id)
UNION ALL SELECT 'payment→order',             count(*) FROM payment_svc.payments p WHERE NOT EXISTS (SELECT 1 FROM order_svc.orders o WHERE o.id = p.order_id)
UNION ALL SELECT 'history→order',             count(*) FROM order_svc.order_status_history h WHERE NOT EXISTS (SELECT 1 FROM order_svc.orders o WHERE o.id = h.order_id)
-- 不变量
-- 先按 (商品, 仓库) 聚合一次再与库存比对：写成“每行库存一个关联子查询”时，reservations 上没有 (product_id, warehouse_id)
-- 索引，每行都要扫一遍预占表（百万级 × 十万级）
UNION ALL SELECT 'stock.reserved = Σ预占',    count(*) FROM inventory_svc.stock s
          LEFT JOIN (SELECT product_id, warehouse_id, sum(quantity) AS q FROM inventory_svc.reservations
                      WHERE status IN ('held','confirmed') GROUP BY 1, 2) r USING (product_id, warehouse_id)
          WHERE s.reserved <> coalesce(r.q, 0)
UNION ALL SELECT 'reserved <= on_hand',       count(*) FROM inventory_svc.stock WHERE reserved > on_hand
UNION ALL SELECT 'total = subtotal - discount', count(*) FROM order_svc.orders WHERE total_cents <> subtotal_cents - discount_cents
UNION ALL SELECT 'order without items',       count(*) FROM order_svc.orders o WHERE NOT EXISTS (SELECT 1 FROM order_svc.order_items i WHERE i.order_id = o.id)
UNION ALL SELECT 'status ≠ 最后一条历史',     count(*) FROM order_svc.orders o
          JOIN (SELECT DISTINCT ON (order_id) order_id, to_status FROM order_svc.order_status_history
                 ORDER BY order_id, changed_at DESC) h ON h.order_id = o.id
          WHERE o.status <> h.to_status
UNION ALL SELECT 'history in default partition', (SELECT count(*) FROM order_svc.order_status_history_default)
UNION ALL SELECT 'archive in default partition', (SELECT count(*) FROM order_svc.outbox_archive_default)
UNION ALL SELECT 'outbox unpublished',        count(*) FROM order_svc.outbox WHERE status <> 'published' OR kafka_published_at IS NULL
-- 只查生成的订单（客户邮箱 @mail.example.org）：生成器让 id 的毫秒时间戳与 created_at 完全一致；
-- 服务实际下的单（冒烟 / 压测）id 由服务生成、created_at 由数据库生成，二者本来就有亚秒级差异，不在此列。
UNION ALL SELECT 'uuidv7 ≠ created_at (generated orders)', count(*) FROM order_svc.orders o
          JOIN catalog.customers c ON c.id = o.customer_id AND c.email LIKE '%@mail.example.org'
          WHERE abs(extract(epoch FROM uuid_extract_timestamp(o.id) - o.created_at)) > 0.001;
