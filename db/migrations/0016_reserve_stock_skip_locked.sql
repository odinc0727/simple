-- 预占热点行时，SELECT ... LIMIT 1 FOR UPDATE 会在最近仓的 stock 行上排 ShareLock 队：
-- 等待者阻塞在 “rechecking updated tuple ... in relation stock”，30s/300qps 压测里
-- 曾有两笔等锁超过 order 的 INVENTORY_TIMEOUT（800ms），被客户端取消
-- （ERROR: canceling statement due to user request），下单返回 503。
--
-- 每个商品在 SH/BJ/SZ 三仓都有充足库存（0008_seed_dev.sql）。先 FOR UPDATE SKIP LOCKED
-- 跳过正在被其他事务更新的最近仓、改走下一近仓，把并发从“单行排队”变成“多仓并行”。
--
-- 多商品订单若已锁住商品 A 再等待商品 B，会和其他“已锁 B 等 A/C”的事务形成活锁
-- （SKIP LOCKED 不进入等待图，死锁检测帮不上忙），一直持锁到 800ms 超时。
-- 因此一次预占必须拿齐全部商品行才 UPDATE/INSERT；拿不齐就靠 PL/pgSQL 内部
-- 子事务（BEGIN … EXCEPTION）回滚已拿到的行锁，再短睡重试。
--
-- FOR UPDATE SKIP LOCKED：https://www.postgresql.org/docs/current/sql-select.html#SQL-FOR-UPDATE-SHARE
-- PL/pgSQL 块是子事务：https://www.postgresql.org/docs/current/plpgsql-structure.html
-- READ COMMITTED 下等待后 recheck 元组：https://www.postgresql.org/docs/current/transaction-iso.html#XACT-READ-COMMITTED

CREATE OR REPLACE FUNCTION inventory_svc.reserve_stock(
    p_order_id uuid,
    p_items    jsonb,
    p_lon      double precision,
    p_lat      double precision,
    p_ttl      interval DEFAULT interval '15 minutes'
) RETURNS TABLE (reservation_id uuid, product_id uuid, warehouse_code text, quantity int, distance_m double precision)
LANGUAGE plpgsql AS $$
#variable_conflict use_column
DECLARE
    v_item   jsonb;
    v_pid    uuid;
    v_qty    int;
    v_stock  record;
    v_point  geography := ST_SetSRID(ST_MakePoint(p_lon, p_lat), 4326)::geography;
BEGIN
    IF EXISTS (SELECT 1 FROM inventory_svc.reservations r WHERE r.order_id = p_order_id AND r.status IN ('held','confirmed')) THEN
        RETURN QUERY
            SELECT r.id, r.product_id, w.code, r.quantity, r.distance_m
            FROM inventory_svc.reservations r JOIN inventory_svc.warehouses w ON w.id = r.warehouse_id
            WHERE r.order_id = p_order_id;
        RETURN;
    END IF;

    LOOP
        BEGIN
            -- 按 product_id 排序加锁，避免两笔订单以相反顺序锁同一批库存行导致死锁
            FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) ORDER BY value->>'product_id' LOOP
                v_pid := (v_item->>'product_id')::uuid;
                v_qty := (v_item->>'quantity')::int;
                IF v_qty IS NULL OR v_qty <= 0 THEN
                    RAISE EXCEPTION 'invalid_quantity: %', v_item USING ERRCODE = '22023';
                END IF;

                SELECT s.id, s.warehouse_id, w.code, ST_Distance(w.location, v_point) AS dist
                  INTO v_stock
                  FROM inventory_svc.stock s
                  JOIN inventory_svc.warehouses w ON w.id = s.warehouse_id
                 WHERE s.product_id = v_pid AND s.on_hand - s.reserved >= v_qty
                 ORDER BY w.location <-> v_point
                 LIMIT 1
                 FOR UPDATE OF s SKIP LOCKED;

                IF NOT FOUND THEN
                    IF NOT EXISTS (
                        SELECT 1 FROM inventory_svc.stock s
                         WHERE s.product_id = v_pid AND s.on_hand - s.reserved >= v_qty
                    ) THEN
                        RAISE EXCEPTION 'insufficient_stock: product % qty %', v_pid, v_qty;
                    END IF;
                    -- 55P03 lock_not_available：触发本圈 EXCEPTION，回滚已拿到的行锁后重试
                    RAISE EXCEPTION 'stock_row_busy' USING ERRCODE = '55P03';
                END IF;

                UPDATE inventory_svc.stock SET reserved = reserved + v_qty WHERE id = v_stock.id;

                INSERT INTO inventory_svc.reservations AS r (order_id, product_id, warehouse_id, quantity, distance_m, expires_at)
                VALUES (p_order_id, v_pid, v_stock.warehouse_id, v_qty, v_stock.dist, clock_timestamp() + p_ttl);
            END LOOP;
            EXIT; -- 全部商品都预占成功
        EXCEPTION
            WHEN SQLSTATE '55P03' THEN
                PERFORM pg_sleep(0.001);
        END;
    END LOOP;

    RETURN QUERY
        SELECT r.id, r.product_id, w.code, r.quantity, r.distance_m
        FROM inventory_svc.reservations r JOIN inventory_svc.warehouses w ON w.id = r.warehouse_id
        WHERE r.order_id = p_order_id;
END
$$;
