-- =============================================================================
-- 0005 order_svc：订单、明细、状态历史（分区）、outbox、inbox
-- =============================================================================
-- 用到的特性：
--   外键 / 联合索引 / 部分索引          https://www.postgresql.org/docs/current/indexes-multicolumn.html
--                                       https://www.postgresql.org/docs/current/indexes-partial.html
--   触发器：状态机校验 + 历史记录      https://www.postgresql.org/docs/current/sql-createtrigger.html
--   声明式分区（按月 RANGE）            https://www.postgresql.org/docs/current/ddl-partitioning.html
--   存储函数 place_order（原子写 订单 + outbox）
--   Transactional Outbox 模式           https://microservices.io/patterns/data/transactional-outbox.html
-- =============================================================================
SET ROLE app_owner;

CREATE TABLE order_svc.orders (
    id               uuid PRIMARY KEY DEFAULT uuidv7(),
    customer_id      uuid   NOT NULL REFERENCES catalog.customers (id) ON DELETE RESTRICT,
    status           text   NOT NULL DEFAULT 'created'
                     CHECK (status IN ('created','paid','shipped','completed','cancelled')),
    subtotal_cents   bigint NOT NULL CHECK (subtotal_cents >= 0),
    discount_cents   bigint NOT NULL DEFAULT 0 CHECK (discount_cents >= 0),
    total_cents      bigint NOT NULL CHECK (total_cents >= 0),
    currency         char(3) NOT NULL DEFAULT 'CNY',
    pricing_degraded boolean NOT NULL DEFAULT false,
    idempotency_key  text,
    ship_to          geography(Point, 4326),
    created_at       timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at       timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK (total_cents = subtotal_cents - discount_cents),
    -- 复合唯一：同一客户的幂等键只能使用一次（NULL 不参与唯一性比较）
    UNIQUE (customer_id, idempotency_key)
);
-- 联合索引：“我的订单”按时间倒序分页
CREATE INDEX orders_customer_created_idx ON order_svc.orders (customer_id, created_at DESC);
-- 联合索引：运营按状态 + 时间查询
CREATE INDEX orders_status_created_idx ON order_svc.orders (status, created_at);

CREATE TABLE order_svc.order_items (
    id               uuid PRIMARY KEY DEFAULT uuidv7(),
    order_id         uuid   NOT NULL REFERENCES order_svc.orders (id) ON DELETE CASCADE,
    product_id       uuid   NOT NULL REFERENCES catalog.products (id) ON DELETE RESTRICT,
    quantity         int    NOT NULL CHECK (quantity > 0),
    unit_price_cents bigint NOT NULL CHECK (unit_price_cents > 0),
    UNIQUE (order_id, product_id)
);
-- 外键列建索引：按商品反查订单、以及 RESTRICT 检查时避免全表扫描
CREATE INDEX order_items_product_idx ON order_svc.order_items (product_id);

-- 状态变更历史：按月分区（PK 必须包含分区键 changed_at）
CREATE TABLE order_svc.order_status_history (
    id          uuid        NOT NULL DEFAULT uuidv7(),
    order_id    uuid        NOT NULL,
    from_status text,
    to_status   text        NOT NULL,
    changed_at  timestamptz NOT NULL DEFAULT clock_timestamp(),
    changed_by  text        NOT NULL DEFAULT current_user,
    PRIMARY KEY (id, changed_at)
) PARTITION BY RANGE (changed_at);
CREATE INDEX order_status_history_order_idx ON order_svc.order_status_history (order_id, changed_at);
-- 默认分区兜底：时间超出已建分区范围时也不会写入失败
CREATE TABLE order_svc.order_status_history_default PARTITION OF order_svc.order_status_history DEFAULT;
SELECT ops.ensure_monthly_partitions('order_svc.order_status_history', 1, 3);

-- ---------------------------------------------------------------------------
-- 触发器 1：订单状态机校验（BEFORE UPDATE）
--   created  -> paid | cancelled
--   paid     -> shipped | cancelled
--   shipped  -> completed
--   其余流转一律拒绝（SQLSTATE 23514 check_violation）
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION order_svc.tg_validate_status_transition() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.status = OLD.status THEN
        RETURN NEW;
    END IF;
    IF NOT (
        (OLD.status = 'created' AND NEW.status IN ('paid','cancelled')) OR
        (OLD.status = 'paid'    AND NEW.status IN ('shipped','cancelled')) OR
        (OLD.status = 'shipped' AND NEW.status = 'completed')
    ) THEN
        RAISE EXCEPTION 'illegal order status transition % -> % (order %)', OLD.status, NEW.status, OLD.id
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END
$$;
CREATE TRIGGER orders_validate_status BEFORE UPDATE OF status ON order_svc.orders
    FOR EACH ROW EXECUTE FUNCTION order_svc.tg_validate_status_transition();

-- 触发器 2：记录状态历史（AFTER INSERT / UPDATE OF status）
CREATE OR REPLACE FUNCTION order_svc.tg_log_status_history() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' OR NEW.status IS DISTINCT FROM OLD.status THEN
        INSERT INTO order_svc.order_status_history (order_id, from_status, to_status)
        VALUES (NEW.id, CASE WHEN TG_OP = 'UPDATE' THEN OLD.status END, NEW.status);
    END IF;
    RETURN NULL;   -- AFTER 触发器返回值被忽略
END
$$;
CREATE TRIGGER orders_log_status AFTER INSERT OR UPDATE OF status ON order_svc.orders
    FOR EACH ROW EXECUTE FUNCTION order_svc.tg_log_status_history();

CREATE TRIGGER orders_set_updated_at BEFORE UPDATE ON order_svc.orders
    FOR EACH ROW EXECUTE FUNCTION ops.tg_set_updated_at();

-- ---------------------------------------------------------------------------
-- Outbox：与业务写入同事务；relay 用 FOR UPDATE SKIP LOCKED 抢占投递
-- ---------------------------------------------------------------------------
CREATE TABLE order_svc.outbox (
    id             uuid PRIMARY KEY DEFAULT uuidv7(),   -- 同时作为消息的 message_id / event_id
    aggregate_type text   NOT NULL,                     -- 例如 'order'
    aggregate_id   uuid   NOT NULL,
    event_type     text   NOT NULL,                     -- 例如 'order.created'，同时作为 RabbitMQ routing key
    payload        jsonb  NOT NULL,
    headers        jsonb  NOT NULL DEFAULT '{}'::jsonb, -- 例如 W3C traceparent，用于跨 MQ 串联链路
    status         text   NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','published','dead')),
    attempt_count  int    NOT NULL DEFAULT 0,
    available_at   timestamptz NOT NULL DEFAULT clock_timestamp(),  -- 下次可投递时间（退避）
    last_error     text,
    created_at     timestamptz NOT NULL DEFAULT clock_timestamp(),
    published_at   timestamptz
);
-- 部分联合索引：relay 只扫描待投递的行，按可投递时间 + id(时间有序) 排序
CREATE INDEX outbox_pending_idx ON order_svc.outbox (available_at, id) WHERE status = 'pending';
CREATE INDEX outbox_aggregate_idx ON order_svc.outbox (aggregate_type, aggregate_id);

-- 消费 payment.* 等事件的 Inbox
CREATE TABLE order_svc.inbox (
    event_id    uuid PRIMARY KEY,
    event_type  text NOT NULL,
    received_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

-- ---------------------------------------------------------------------------
-- place_order：一个事务内写 订单 + 明细 + outbox(order.created)
-- 业务配额：同一客户 1 分钟内最多 p_max_per_minute 笔（应用层限流的数据库实现）
-- 幂等：同一 (customer_id, idempotency_key) 重复调用返回已有订单 id，不重复写 outbox
-- ---------------------------------------------------------------------------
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
    WHERE customer_id = p_customer_id AND created_at > clock_timestamp() - interval '1 minute';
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

-- 订单汇总视图（BFF / 运营查询）。security_invoker：以查询者身份执行，从而让 orders 上的 RLS 生效
-- https://www.postgresql.org/docs/current/sql-createview.html （security_invoker 选项）
CREATE VIEW order_svc.v_order_summary WITH (security_invoker = true) AS
SELECT o.id, o.customer_id, o.status, o.total_cents, o.discount_cents, o.pricing_degraded,
       count(i.id) AS line_count, coalesce(sum(i.quantity), 0) AS item_count,
       o.created_at, o.updated_at
FROM order_svc.orders o
LEFT JOIN order_svc.order_items i ON i.order_id = o.id
GROUP BY o.id;

-- ---------------------------------------------------------------------------
-- 行级安全（RLS）：https://www.postgresql.org/docs/current/ddl-rowsecurity.html
--   order_svc / notification_svc / analyst_ro：可见全部订单
--   bff_reader：只能看到会话变量 app.customer_id 对应客户的订单
--     用法：SET app.customer_id = '<uuid>'; SELECT * FROM order_svc.v_order_summary;
-- ---------------------------------------------------------------------------
ALTER TABLE order_svc.orders ENABLE ROW LEVEL SECURITY;
CREATE POLICY orders_service_all ON order_svc.orders
    FOR ALL TO order_svc, notification_svc, analyst_ro USING (true) WITH CHECK (true);
CREATE POLICY orders_bff_own ON order_svc.orders
    FOR SELECT TO bff_reader
    USING (customer_id = nullif(current_setting('app.customer_id', true), '')::uuid);
