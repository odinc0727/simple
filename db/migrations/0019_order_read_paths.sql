-- =============================================================================
-- 0019 订单读路径：时间线分区裁剪、place_order 配额计数走索引范围
-- =============================================================================
-- 证据（2026-11-26 UTC+8，compose 栈，压测后约 4.3 万订单，详见 docs/db-performance.md）：
--
-- 1) order_svc.order_timeline(p_order_id)：order_status_history 按 changed_at 月分区，但查询只有
--    order_id 条件，没有分区键，规划期/执行期都无法裁剪，每次调用要探查全部 6 个分区的索引
--    （p202610…p202702 + default，其中 5 个对该订单必然为空），13 个 buffer 里只有 3 个是有用的。
--    分区会随 ops.ensure_monthly_partitions 每月增加，旧分区不删时这个放大会线性增长。
--    修复：先按主键取订单的 created_at，再加 changed_at >= created_at - 1 day 条件。该值来自子查询（InitPlan），
--    执行器在启动时做“初始裁剪”（Subplans Removed），只扫订单创建当月及之后的分区。
--    历史行由 orders 的 AFTER 触发器写入，changed_at 一定不早于 created_at；留 1 天余量防时钟回拨。
--    归属校验不变：订单不属于 app.customer_id 时子查询为 NULL，changed_at >= NULL 不成立，返回空。
--
-- 2) place_order 的每客户每分钟配额：
--        count(*) ... WHERE customer_id = $1 AND created_at > clock_timestamp() - interval '1 minute'
--    clock_timestamp() 是 VOLATILE，只能当 Filter：Index Only Scan 的 Index Cond 只有 customer_id，
--    要把该客户的全部历史订单读一遍再过滤（实测 Rows Removed by Filter 随客户历史订单数线性增长）。
--    改用 now()（STABLE，事务开始时刻）后 created_at 也进入 Index Cond，只读最近一分钟的索引项。
--    place_order 由 order 服务以单语句事务调用，now() 与 clock_timestamp() 相差不到毫秒级，配额语义不变。
--
-- 文档：
--   分区裁剪（含执行期初始裁剪）https://www.postgresql.org/docs/19/ddl-partitioning.html#DDL-PARTITION-PRUNING
--   函数易变性分类              https://www.postgresql.org/docs/19/xfunc-volatility.html
--   当前时间函数                https://www.postgresql.org/docs/19/functions-datetime.html#FUNCTIONS-DATETIME-CURRENT
--   SECURITY DEFINER 注意事项    https://www.postgresql.org/docs/19/sql-createfunction.html#SQL-CREATEFUNCTION-SECURITY
-- =============================================================================
SET ROLE app_owner;

-- 签名、返回列、SECURITY DEFINER 与 search_path 都与 0013 相同（CREATE OR REPLACE 保留原有授权）
CREATE OR REPLACE FUNCTION order_svc.order_timeline(p_order_id uuid)
RETURNS TABLE (from_status text, to_status text, changed_at timestamptz, changed_by text)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT h.from_status, h.to_status, h.changed_at, h.changed_by
      FROM order_svc.order_status_history h
     WHERE h.order_id = p_order_id
       -- 分区键条件：值来自 InitPlan，执行器启动时据此裁掉订单创建之前的分区
       AND h.changed_at >= (SELECT o.created_at - interval '1 day'
                              FROM order_svc.orders o
                             WHERE o.id = p_order_id
                               AND o.customer_id = nullif(current_setting('app.customer_id', true), '')::uuid)
     ORDER BY h.changed_at, h.id
$$;

-- 与 0005 相同，只把配额计数里的 clock_timestamp() 换成 now()
CREATE OR REPLACE FUNCTION order_svc.place_order(
    p_order_id         uuid,
    p_customer_id      uuid,
    p_items            jsonb,      -- [{"product_id": "...", "quantity": 1, "unit_price_cents": 100}]
    p_subtotal_cents   bigint,
    p_discount_cents   bigint,
    p_pricing_degraded boolean,
    p_ship_lon         double precision,
    p_ship_lat         double precision,
    p_idempotency_key  text,
    p_headers          jsonb DEFAULT '{}'::jsonb,
    p_max_per_minute   int   DEFAULT 30
) RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE
    v_existing uuid;
    v_recent   int;
BEGIN
    IF p_idempotency_key IS NOT NULL THEN
        SELECT id INTO v_existing FROM order_svc.orders
        WHERE customer_id = p_customer_id AND idempotency_key = p_idempotency_key;
        IF FOUND THEN
            RETURN v_existing;
        END IF;
    END IF;

    SELECT count(*) INTO v_recent FROM order_svc.orders
    WHERE customer_id = p_customer_id AND created_at > now() - interval '1 minute';   -- now()：STABLE，可作为索引条件（见文件头）
    IF v_recent >= p_max_per_minute THEN
        RAISE EXCEPTION 'order_quota_exceeded: customer % placed % orders in the last minute', p_customer_id, v_recent
            USING ERRCODE = 'P0001', HINT = 'retry later';
    END IF;

    INSERT INTO order_svc.orders (id, customer_id, subtotal_cents, discount_cents, total_cents,
                                  pricing_degraded, idempotency_key, ship_to)
    VALUES (p_order_id, p_customer_id, p_subtotal_cents, p_discount_cents, p_subtotal_cents - p_discount_cents,
            p_pricing_degraded, p_idempotency_key,
            ST_SetSRID(ST_MakePoint(p_ship_lon, p_ship_lat), 4326)::geography);

    INSERT INTO order_svc.order_items (order_id, product_id, quantity, unit_price_cents)
    SELECT p_order_id, (e->>'product_id')::uuid, (e->>'quantity')::int, (e->>'unit_price_cents')::bigint
    FROM jsonb_array_elements(p_items) e;

    INSERT INTO order_svc.outbox (aggregate_type, aggregate_id, event_type, payload, headers)
    VALUES ('order', p_order_id, 'order.created',
            jsonb_build_object(
                'order_id', p_order_id,
                'customer_id', p_customer_id,
                'items', p_items,
                'subtotal_cents', p_subtotal_cents,
                'discount_cents', p_discount_cents,
                'total_cents', p_subtotal_cents - p_discount_cents,
                'pricing_degraded', p_pricing_degraded),
            p_headers);
    RETURN p_order_id;
END
$$;
