-- 压测前“大促备货”：给热卖商品的每个有库存记录的仓补货，使每行可售量（on_hand - reserved）至少为 :min。
-- 为什么需要：数据集按日常销量备货（30–120 天），而 k6 300/s × 120s 一轮约 3.7 万单 ≈ 日常 12 天的量，
--   热卖 Top 1 商品一轮要卖约 3 千件；连续 5 轮后热门 SKU 售罄，下单返回 409 insufficient stock（业务上正确，
--   但会让压测变成测“缺货”）。真实大促前仓库也会提前备货，这里按同样思路只补热卖品，长尾库存分布不变。
-- 范围与 e2e/seed/sql/export-hot.sql 一致：在售的生成商品中历史销量前 3000（不看当前库存，售罄的也补）。
-- 只改 on_hand，不动 reserved，所以对账（预占合计 = reserved）不受影响；记录到 ops.jobs（inventory.restock）。
-- 用法：psql -v min=5000 -f e2e/seed/sql/restock-hot.sql（e2e/seed/seed-restock.sh 封装）
WITH hot AS (
    SELECT i.product_id
      FROM order_svc.order_items i JOIN catalog.products p ON p.id = i.product_id
     WHERE p.active AND p.sku LIKE 'SKU%'
     GROUP BY i.product_id ORDER BY sum(i.quantity) DESC LIMIT 3000),
up AS (
    UPDATE inventory_svc.stock s
       SET on_hand = s.reserved + :min
      FROM hot
     WHERE s.product_id = hot.product_id AND s.on_hand - s.reserved < :min
    RETURNING s.product_id)
SELECT ops.record_job('inventory.restock', 'succeeded', now(), (SELECT count(*)::int FROM up),
                      'hot top 3000, min available per stock row = ' || :min);
