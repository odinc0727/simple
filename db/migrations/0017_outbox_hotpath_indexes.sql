-- order 的 backlog gauge 每 5 秒查一次 ops.v_outbox_status，归档作业每分钟
-- DELETE 已投递且超过一天的行。两者原先都顺序扫描整张 outbox：
-- 压测堆到数十万行后，单次聚合/删除可达 0.7–1.3s，和 reserve_stock 抢 IO，
-- 把库存预占推过 INVENTORY_TIMEOUT（800ms），下单返回 503。
--
-- 部分索引让 pending/dead 计数和“按 published_at 归档”走索引而不扫全表。
-- 部分索引：https://www.postgresql.org/docs/current/indexes-partial.html

CREATE INDEX IF NOT EXISTS outbox_dead_idx
    ON order_svc.outbox (created_at) WHERE status = 'dead';

CREATE INDEX IF NOT EXISTS outbox_published_at_idx
    ON order_svc.outbox (published_at) WHERE status = 'published';

-- clock_timestamp() 是 VOLATILE，规划器不肯用 published_at 索引，归档会顺序扫描整张 outbox。
-- now() / statement_timestamp() 是 STABLE，可以按“当前语句开始时刻”走范围扫描。
-- 函数稳定性：https://www.postgresql.org/docs/current/xfunc-volatility.html
CREATE OR REPLACE PROCEDURE ops.archive_published_outbox_v2(
    p_older_than    interval DEFAULT interval '1 day',
    p_require_kafka boolean  DEFAULT true,
    INOUT p_moved   int      DEFAULT 0)
LANGUAGE plpgsql AS $$
BEGIN
    WITH moved AS (
        DELETE FROM order_svc.outbox
        WHERE status = 'published' AND published_at < now() - p_older_than
          AND (NOT p_require_kafka OR kafka_published_at IS NOT NULL)
        RETURNING *
    )
    INSERT INTO ops.outbox_archive SELECT * FROM moved;
    GET DIAGNOSTICS p_moved = ROW_COUNT;
END
$$;
