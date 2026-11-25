-- =============================================================================
-- 0012 payment_svc（C payment-adapter 使用）+ 订单支付 Saga 函数 + 新服务角色
-- =============================================================================
-- 流程（基于事件的编排 / Choreography Saga）：
--   支付渠道回调 → payment-adapter 验签 → payment_svc.record_payment()
--        同一事务写 payments + payment_svc.outbox(payment.succeeded | payment.failed)
--   → RabbitMQ → order 消费：
--        payment.succeeded → order_svc.apply_payment() 订单 created→paid，写 outbox(order.paid)
--        payment.failed    → order_svc.apply_payment() 订单 created→cancelled，写 outbox(order.cancelled)
--   → inventory 消费 order.cancelled 释放预占；notification 消费 order.paid 发送通知
-- Saga 模式：https://microservices.io/patterns/data/saga.html
-- =============================================================================
DO $$
DECLARE r text;
BEGIN
    FOREACH r IN ARRAY ARRAY['payment_svc','recommendation_svc'] LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('CREATE ROLE %I LOGIN PASSWORD %L', r, r);
        END IF;
    END LOOP;
END
$$;
CREATE SCHEMA IF NOT EXISTS payment_svc AUTHORIZATION app_owner;
SET ROLE app_owner;

CREATE TABLE payment_svc.payments (
    id              uuid PRIMARY KEY DEFAULT uuidv7(),
    order_id        uuid   NOT NULL,                       -- 跨服务引用，不建外键（服务自治）
    amount_cents    bigint NOT NULL CHECK (amount_cents >= 0),
    status          text   NOT NULL CHECK (status IN ('succeeded','failed')),
    provider        text   NOT NULL DEFAULT 'mockpay',
    provider_txn_id text   NOT NULL,
    raw             jsonb  NOT NULL,                       -- 原始回调报文，便于对账
    created_at      timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (provider, provider_txn_id)                     -- 渠道流水号唯一：回调重放幂等
);
CREATE INDEX payments_order_idx ON payment_svc.payments (order_id, created_at DESC);

-- 与 order_svc.outbox 结构一致，便于复用 relay 逻辑与运维视图
CREATE TABLE payment_svc.outbox (LIKE order_svc.outbox INCLUDING DEFAULTS INCLUDING CONSTRAINTS);
ALTER TABLE payment_svc.outbox ADD PRIMARY KEY (id);
CREATE INDEX payment_outbox_pending_idx ON payment_svc.outbox (available_at, id) WHERE status = 'pending';

-- 记录一次支付回调（幂等）：返回 (payment_id, created)；created=false 表示重放的回调
CREATE OR REPLACE FUNCTION payment_svc.record_payment(
    p_order_id uuid, p_amount_cents bigint, p_status text, p_provider_txn_id text, p_raw jsonb,
    p_headers jsonb DEFAULT '{}'::jsonb,
    OUT payment_id uuid, OUT created boolean)
LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO payment_svc.payments (order_id, amount_cents, status, provider_txn_id, raw)
    VALUES (p_order_id, p_amount_cents, p_status, p_provider_txn_id, p_raw)
    ON CONFLICT (provider, provider_txn_id) DO NOTHING
    RETURNING id INTO payment_id;
    IF payment_id IS NULL THEN
        SELECT id INTO payment_id FROM payment_svc.payments
        WHERE provider = 'mockpay' AND provider_txn_id = p_provider_txn_id;
        created := false;
        RETURN;
    END IF;
    created := true;
    INSERT INTO payment_svc.outbox (aggregate_type, aggregate_id, event_type, payload, headers)
    VALUES ('payment', payment_id, 'payment.' || p_status,
            jsonb_build_object('payment_id', payment_id, 'order_id', p_order_id,
                               'amount_cents', p_amount_cents, 'provider_txn_id', p_provider_txn_id),
            p_headers);
END
$$;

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

-- 运维视图：加入 payment_svc 的 outbox
CREATE OR REPLACE VIEW ops.v_outbox_status AS
SELECT 'order_svc'::text AS source, status, count(*) AS messages, max(attempt_count) AS max_attempts,
       min(created_at) AS oldest_created_at,
       extract(epoch FROM clock_timestamp() - min(created_at))::bigint AS oldest_age_seconds
FROM order_svc.outbox GROUP BY status
UNION ALL
SELECT 'payment_svc', status, count(*), max(attempt_count), min(created_at),
       extract(epoch FROM clock_timestamp() - min(created_at))::bigint
FROM payment_svc.outbox GROUP BY status;

-- ---- 授权 ----
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA payment_svc FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION order_svc.apply_payment(uuid, uuid, boolean, bigint, jsonb) FROM PUBLIC;
GRANT USAGE ON SCHEMA payment_svc TO payment_svc;
GRANT SELECT, INSERT ON payment_svc.payments TO payment_svc;
GRANT SELECT, INSERT, UPDATE ON payment_svc.outbox TO payment_svc;
GRANT EXECUTE ON FUNCTION payment_svc.record_payment(uuid, bigint, text, text, jsonb, jsonb) TO payment_svc;

GRANT EXECUTE ON FUNCTION order_svc.apply_payment(uuid, uuid, boolean, bigint, jsonb) TO order_svc;

GRANT USAGE ON SCHEMA catalog TO recommendation_svc;
GRANT SELECT (id, sku, name, active, embedding) ON catalog.products TO recommendation_svc;
GRANT EXECUTE ON FUNCTION catalog.similar_products(uuid, int) TO recommendation_svc;

-- BFF：读取任务状态视图（运维面板）与通知记录（RLS 之外的只读运维数据）
GRANT USAGE ON SCHEMA ops TO bff_reader;
GRANT SELECT ON ops.v_outbox_status, ops.v_inbox_status, ops.v_job_latest, ops.v_stock_levels TO bff_reader;
GRANT USAGE ON SCHEMA payment_svc, notification_svc TO analyst_ro;
GRANT SELECT ON payment_svc.payments TO analyst_ro;
