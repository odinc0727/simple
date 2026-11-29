-- 压测样本（e2e/seed/seed-load.sh 导出为 e2e/loadtest/data/hot.json，k6 读取）：
--   products   在售且各仓可售合计 >= 500 件的商品，按历史销量取前 3000，weight = 历史销量（k6 按权重抽样 → 热卖品更常被买）
--   customers  有历史订单的客户随机 :customers 个（compose 20000；K8S 10000——ConfigMap 上限 1 MiB，2 万个约 1.4 MB），weight = 历史订单数（封顶 30，避免单个客户触发“每分钟 30 单”的业务配额），附收货坐标
--   keywords   搜索词由 seed-load.sh 从 e2e/seed/catalog_data.py 的商品主体词补充（整词 + 末两字，如“蓝牙耳机”“耳机”）
--   categories 一级 / 叶子类目编码
SELECT json_build_object(
  'products', (SELECT json_agg(json_build_array(id, weight, price_cents) ORDER BY weight DESC) FROM (
      SELECT p.id, sum(i.quantity) AS weight, p.price_cents
        FROM order_svc.order_items i JOIN catalog.products p ON p.id = i.product_id
       WHERE p.active AND p.sku LIKE 'SKU%'
         AND (SELECT sum(on_hand - reserved) FROM inventory_svc.stock s WHERE s.product_id = p.id) >= 500
       GROUP BY p.id ORDER BY 2 DESC LIMIT 3000) x),
  'customers', (SELECT json_agg(json_build_array(id, least(n, 30), round(ST_X(home::geometry)::numeric, 4), round(ST_Y(home::geometry)::numeric, 4))) FROM (
      SELECT c.id, c.home, count(*) AS n
        FROM catalog.customers c JOIN order_svc.orders o ON o.customer_id = c.id
       WHERE c.email LIKE '%@mail.example.org'
       GROUP BY c.id ORDER BY hashtext(c.id::text) LIMIT :customers) y),
  'categories', (SELECT json_agg(code ORDER BY sort, code) FROM catalog.categories)
);
