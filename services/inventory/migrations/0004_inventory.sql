-- =============================================================================
-- 0004 inventory_svc：仓库、库存、预占、inbox
-- =============================================================================
-- 用到的特性：
--   外键（含复合外键）        https://www.postgresql.org/docs/current/ddl-constraints.html#DDL-CONSTRAINTS-FK
--   PostGIS KNN (<->) 与 ST_Distance  https://postgis.net/docs/geometry_distance_knn.html
--                                     https://postgis.net/docs/ST_Distance.html
--   PL/pgSQL 函数、行锁 FOR UPDATE    https://www.postgresql.org/docs/current/plpgsql.html
--                                     https://www.postgresql.org/docs/current/sql-select.html#SQL-FOR-UPDATE-SHARE
-- 并发正确性：预占时对库存行加 FOR UPDATE 锁，并由 CHECK (reserved <= on_hand) 兜底，绝不超卖。
-- =============================================================================
SET ROLE app_owner;

CREATE TABLE inventory_svc.warehouses (
    id         uuid PRIMARY KEY DEFAULT uuidv7(),
    code       text NOT NULL UNIQUE,
    name       text NOT NULL,
    location   geography(Point, 4326) NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
-- GiST 空间索引：支撑 KNN 最近仓库查询
CREATE INDEX warehouses_location_gist ON inventory_svc.warehouses USING gist (location);

CREATE TABLE inventory_svc.stock (
    id           uuid PRIMARY KEY DEFAULT uuidv7(),
    product_id   uuid NOT NULL REFERENCES catalog.products (id) ON DELETE RESTRICT,
    warehouse_id uuid NOT NULL REFERENCES inventory_svc.warehouses (id) ON DELETE RESTRICT,
    on_hand      int  NOT NULL CHECK (on_hand >= 0),
    reserved     int  NOT NULL DEFAULT 0 CHECK (reserved >= 0),
    updated_at   timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK (reserved <= on_hand),                       -- 不超卖的最后一道防线
    UNIQUE (product_id, warehouse_id)                  -- 复合唯一：被预占表复合外键引用
);
CREATE TRIGGER stock_set_updated_at BEFORE UPDATE ON inventory_svc.stock
    FOR EACH ROW EXECUTE FUNCTION ops.tg_set_updated_at();

CREATE TABLE inventory_svc.reservations (
    id           uuid PRIMARY KEY DEFAULT uuidv7(),
    order_id     uuid NOT NULL,                        -- 订单在 order_svc，跨服务不建外键（服务自治）
    product_id   uuid NOT NULL,
    warehouse_id uuid NOT NULL,
    quantity     int  NOT NULL CHECK (quantity > 0),
    status       text NOT NULL DEFAULT 'held' CHECK (status IN ('held','confirmed','released','expired')),
    distance_m   double precision,
    expires_at   timestamptz NOT NULL,
    created_at   timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at   timestamptz NOT NULL DEFAULT clock_timestamp(),
    -- 复合外键：预占必须指向一条真实存在的 (商品, 仓库) 库存记录
    FOREIGN KEY (product_id, warehouse_id) REFERENCES inventory_svc.stock (product_id, warehouse_id),
    UNIQUE (order_id, product_id)                      -- 同一订单同一商品只预占一次（幂等）
);
-- 联合 + 部分索引：后台任务扫描“已过期且仍 held”的预占
CREATE INDEX reservations_held_expires_idx ON inventory_svc.reservations (expires_at) WHERE status = 'held';
CREATE TRIGGER reservations_set_updated_at BEFORE UPDATE ON inventory_svc.reservations
    FOR EACH ROW EXECUTE FUNCTION ops.tg_set_updated_at();

-- 消费端 Inbox：event_id 主键实现幂等（重复投递 INSERT ... ON CONFLICT DO NOTHING 返回 0 行即跳过）
CREATE TABLE inventory_svc.inbox (
    event_id     uuid PRIMARY KEY,
    event_type   text NOT NULL,
    received_at  timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX inbox_type_received_idx ON inventory_svc.inbox (event_type, received_at DESC);

-- 按距离列出拥有某商品可用库存的仓库（KNN 排序 + 精确球面距离）
CREATE OR REPLACE FUNCTION inventory_svc.nearest_warehouses(p_product_id uuid, p_lon double precision, p_lat double precision, p_limit int DEFAULT 3)
RETURNS TABLE (warehouse_id uuid, code text, available int, distance_m double precision)
LANGUAGE sql STABLE AS $$
    SELECT w.id, w.code, s.on_hand - s.reserved,
           ST_Distance(w.location, ST_SetSRID(ST_MakePoint(p_lon, p_lat), 4326)::geography)
    FROM inventory_svc.warehouses w
    JOIN inventory_svc.stock s ON s.warehouse_id = w.id AND s.product_id = p_product_id
    WHERE s.on_hand - s.reserved > 0
    ORDER BY w.location <-> ST_SetSRID(ST_MakePoint(p_lon, p_lat), 4326)::geography
    LIMIT p_limit;
$$;

-- 预占库存：为每个商品选择“最近且库存足够”的仓库，一个事务内完成。
-- 幂等：同一 order_id 已有 held/confirmed 预占时直接返回已有结果。
-- 库存不足：抛出 SQLSTATE 'P0001' 且消息以 'insufficient_stock' 开头，服务端映射为 gRPC FAILED_PRECONDITION。
CREATE OR REPLACE FUNCTION inventory_svc.reserve_stock(
    p_order_id uuid,
    p_items    jsonb,              -- [{"product_id": "...", "quantity": 2}, ...]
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
         FOR UPDATE OF s;                                -- 锁住选中的库存行

        IF NOT FOUND THEN
            RAISE EXCEPTION 'insufficient_stock: product % qty %', v_pid, v_qty;
        END IF;

        UPDATE inventory_svc.stock SET reserved = reserved + v_qty WHERE id = v_stock.id;

        RETURN QUERY
            INSERT INTO inventory_svc.reservations AS r (order_id, product_id, warehouse_id, quantity, distance_m, expires_at)
            VALUES (p_order_id, v_pid, v_stock.warehouse_id, v_qty, v_stock.dist, clock_timestamp() + p_ttl)
            RETURNING r.id, r.product_id, v_stock.code, r.quantity, r.distance_m;
    END LOOP;
END
$$;

-- 确认预占：订单已落库（消费 order.created 时调用）。返回确认条数。
CREATE OR REPLACE FUNCTION inventory_svc.confirm_reservation(p_order_id uuid) RETURNS int
LANGUAGE sql AS $$
    WITH c AS (
        UPDATE inventory_svc.reservations SET status = 'confirmed'
        WHERE order_id = p_order_id AND status = 'held'
        RETURNING 1
    ) SELECT count(*)::int FROM c;
$$;

-- 释放预占（下单失败补偿、订单取消）。把 reserved 加回去。
CREATE OR REPLACE FUNCTION inventory_svc.release_reservation(p_order_id uuid, p_to_status text DEFAULT 'released') RETURNS int
LANGUAGE plpgsql AS $$
DECLARE v_n int;
BEGIN
    WITH r AS (
        UPDATE inventory_svc.reservations SET status = p_to_status
        WHERE order_id = p_order_id AND status IN ('held','confirmed')
        RETURNING product_id, warehouse_id, quantity
    ), s AS (
        UPDATE inventory_svc.stock st SET reserved = st.reserved - agg.q
        FROM (SELECT product_id, warehouse_id, sum(quantity)::int q FROM r GROUP BY 1,2) agg
        WHERE st.product_id = agg.product_id AND st.warehouse_id = agg.warehouse_id
        RETURNING 1
    ) SELECT count(*) INTO v_n FROM r;
    RETURN v_n;
END
$$;

-- 存储过程（PROCEDURE，可在内部 COMMIT）：分批释放过期预占，避免长事务。
-- 文档：https://www.postgresql.org/docs/current/sql-createprocedure.html
--      https://www.postgresql.org/docs/current/plpgsql-transactions.html
CREATE OR REPLACE PROCEDURE inventory_svc.release_expired_reservations(INOUT p_released int DEFAULT 0, p_batch int DEFAULT 100)
LANGUAGE plpgsql AS $$
DECLARE
    v_order uuid;
BEGIN
    p_released := 0;
    LOOP
        SELECT order_id INTO v_order
        FROM inventory_svc.reservations
        WHERE status = 'held' AND expires_at < clock_timestamp()
        LIMIT 1
        FOR UPDATE SKIP LOCKED;
        EXIT WHEN NOT FOUND;
        p_released := p_released + inventory_svc.release_reservation(v_order, 'expired');
        IF p_released % p_batch = 0 THEN
            COMMIT;                                     -- 分批提交
        END IF;
    END LOOP;
END
$$;
