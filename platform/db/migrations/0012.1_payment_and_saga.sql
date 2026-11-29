-- =============================================================================
-- 基线迁移 0012.1（冻结，勿改）：拆分自旧的 db/migrations/0012_payment_and_saga.sql
-- 归属：platform。内容：新登录角色 payment_svc / recommendation_svc
-- 全新库：迁移执行器按全局版本序（0012.1、0012.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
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
