-- =============================================================================
-- 基线迁移 0012.3（冻结，勿改）：拆分自旧的 db/migrations/0012_payment_and_saga.sql
-- 归属：order。内容：order_svc.apply_payment（支付 Saga 的订单侧）
-- 全新库：迁移执行器按全局版本序（0012.1、0012.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
SET ROLE app_owner;

-- order 侧：应用支付结果（由 order 服务消费 payment.* 时在 inbox 同一事务内调用）
-- 返回最终订单状态；金额不符时不改状态并抛错（进入重试 → 死信，人工对账）
CREATE OR REPLACE FUNCTION order_svc.apply_payment(p_order_id uuid, p_payment_id uuid, p_succeeded boolean,
                                                   p_amount_cents bigint, p_headers jsonb DEFAULT '{}'::jsonb)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    v_order order_svc.orders%ROWTYPE;
    v_next  text;
BEGIN
    SELECT * INTO v_order FROM order_svc.orders WHERE id = p_order_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'order_not_found: %', p_order_id;
    END IF;
    IF v_order.status <> 'created' THEN
        RETURN v_order.status;                 -- 已处理过（或已取消），保持幂等
    END IF;
    IF p_succeeded AND p_amount_cents <> v_order.total_cents THEN
        RAISE EXCEPTION 'amount_mismatch: order % expects % got %', p_order_id, v_order.total_cents, p_amount_cents;
    END IF;
    v_next := CASE WHEN p_succeeded THEN 'paid' ELSE 'cancelled' END;
    UPDATE order_svc.orders SET status = v_next WHERE id = p_order_id;   -- 触发器校验状态机并记录历史
    INSERT INTO order_svc.outbox (aggregate_type, aggregate_id, event_type, payload, headers)
    VALUES ('order', p_order_id, 'order.' || v_next,
            jsonb_build_object('order_id', p_order_id, 'customer_id', v_order.customer_id,
                               'payment_id', p_payment_id, 'total_cents', v_order.total_cents),
            p_headers);
    RETURN v_next;
END
$$;
REVOKE EXECUTE ON FUNCTION order_svc.apply_payment(uuid, uuid, boolean, bigint, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION order_svc.apply_payment(uuid, uuid, boolean, bigint, jsonb) TO order_svc;
