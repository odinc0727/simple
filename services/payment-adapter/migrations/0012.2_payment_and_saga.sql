-- =============================================================================
-- 基线迁移 0012.2（冻结，勿改）：拆分自旧的 db/migrations/0012_payment_and_saga.sql
-- 归属：payment。内容：payment_svc schema、表、record_payment 与授权
-- 全新库：迁移执行器按全局版本序（0012.1、0012.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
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

-- ---- 授权 ----
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA payment_svc FROM PUBLIC;
GRANT USAGE ON SCHEMA payment_svc TO payment_svc;
GRANT SELECT, INSERT ON payment_svc.payments TO payment_svc;
GRANT SELECT, INSERT, UPDATE ON payment_svc.outbox TO payment_svc;
GRANT EXECUTE ON FUNCTION payment_svc.record_payment(uuid, bigint, text, text, jsonb, jsonb) TO payment_svc;
-- 旧 0012 此处还有一句 GRANT USAGE ON SCHEMA notification_svc TO analyst_ro（与 0011 重复，拆分时省略，效果相同）
GRANT USAGE ON SCHEMA payment_svc TO analyst_ro;
GRANT SELECT ON payment_svc.payments TO analyst_ro;
