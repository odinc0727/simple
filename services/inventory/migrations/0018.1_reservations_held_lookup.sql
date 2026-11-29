-- =============================================================================
-- 基线迁移 0018.1（冻结，勿改）：拆分自旧的 db/migrations/0018_reservations_held_lookup.sql
-- 归属：inventory。内容：预占索引与过期扫描
-- 全新库：迁移执行器按全局版本序（0018.1、0018.2 …）跨 owner 执行全部基线，结果与旧的单目录迁移逐字节一致；
-- 旧库（已执行过旧 0001–0026）：只登记到本 owner 的账本，不重新执行。见 platform/db/migrate/README.md
-- =============================================================================
-- =============================================================================
-- 0018 预占：确认按 order_id 走唯一索引；过期扫描用 STABLE 的 now()；补齐种子表统计信息
-- =============================================================================
-- 证据（2026-11-26 UTC+8，compose 栈，k6 order.js 300/s，详见 docs/db-performance.md）：
--
-- 1) confirm_reservation 里的
--        UPDATE inventory_svc.reservations SET status = 'confirmed' WHERE order_id = $1 AND status = 'held'
--    无论通用计划还是定制计划，都选了过期扫描用的部分索引
--    reservations_held_expires_idx (expires_at) WHERE status = 'held'，order_id 只能当 Filter：
--        Index Scan using reservations_held_expires_idx  Filter: ((order_id = $1) AND (status = 'held'))
--    原因：统计信息里 status 的 MCV 是 {confirmed: 0.99997}，规划器以为 held 行几乎为 0，扫整个部分索引最便宜；
--    实际压测中 held 行有数百条，外加已确认但尚未被 VACUUM 清理的死索引项（每条都要回表判可见性）。
--    20s 压测窗口内该索引被扫 5,518 次、读 1,074,881 个索引项；确认语句均摊 123 个 buffer/次（应为 ~20）。
--
--    修复：让这条部分索引的谓词“只有过期扫描能推出来”。谓词里加 quantity > 0：
--      - 表上有 CHECK (quantity > 0)，所有行都满足，索引内容与原来完全相同，写入开销不变；
--      - 规划器只在查询条件能推出索引谓词时才考虑部分索引（predicate implication），
--        confirm 的条件推不出 quantity > 0 → 回到唯一索引 (order_id, product_id)，order_id 成为 Index Cond；
--      - 过期扫描显式写上 quantity > 0，仍然命中这条索引。
--    为什么不另建 (order_id) WHERE status='held'：在事务里试过，两条同谓词的部分索引会让过期扫描
--    反过来选中新索引、把 expires_at 退化成 Filter（还要全量排序）；多一条索引也多一份写放大。
--    为什么不用 “expires_at IS NOT NULL” 做区分：expires_at 是 NOT NULL 列，PG 会把这个条件当恒真消掉，试跑无效。
--    注意：手工查询过期预占时也要带上 quantity > 0 才能走这条索引（docs/runbooks/compensation.md 已同步）。
--
-- 2) release_expired_reservations 的 expires_at < clock_timestamp()：clock_timestamp() 是 VOLATILE，
--    不能作为索引条件（只能逐行 Filter），没有过期行时要把整个 held 部分索引连同死项扫完（压测中 1,517 buffer/次）。
--    改用 now()（STABLE，事务开始时刻）后成为 Index Cond，只访问真正过期的那一段。
--    过程内部每 p_batch 条 COMMIT 一次，新事务的 now() 随之前进，语义与原来一致（误差为一个批次的耗时）。
--
-- 3) catalog.products / inventory_svc.warehouses 只有个位数行，种子写入远低于 autovacuum 的
--    分析阈值（autovacuum_analyze_threshold 50 + 10%），pg_class.reltuples 一直是 -1（从未 ANALYZE），
--    规划器按默认值估算 products 为 205 行（实际 5 行）。迁移末尾显式 ANALYZE 种子表。
--
-- 文档：
--   部分索引与谓词推导 https://www.postgresql.org/docs/19/indexes-partial.html
--   函数易变性分类     https://www.postgresql.org/docs/19/xfunc-volatility.html
--   now() / clock_timestamp()  https://www.postgresql.org/docs/19/functions-datetime.html#FUNCTIONS-DATETIME-CURRENT
--   通用计划与定制计划 https://www.postgresql.org/docs/19/sql-prepare.html#SQL-PREPARE-NOTES
--   autovacuum 分析阈值 https://www.postgresql.org/docs/19/routine-vacuuming.html#AUTOVACUUM
--   ANALYZE            https://www.postgresql.org/docs/19/sql-analyze.html
--
-- 生产环境注意：迁移在事务里执行，CREATE INDEX 不能用 CONCURRENTLY，建索引期间会阻塞对 reservations 的写入。
-- 大表请在迁移窗口外先手工执行（之后本迁移只做一次很快的 DROP/RENAME）：
--   CREATE INDEX CONCURRENTLY reservations_held_expires_v2_idx ON inventory_svc.reservations (expires_at)
--       WHERE status = 'held' AND quantity > 0;
-- CONCURRENTLY：https://www.postgresql.org/docs/19/sql-createindex.html#SQL-CREATEINDEX-CONCURRENTLY
-- =============================================================================
SET ROLE app_owner;

CREATE INDEX IF NOT EXISTS reservations_held_expires_v2_idx
    ON inventory_svc.reservations (expires_at) WHERE status = 'held' AND quantity > 0;
DROP INDEX IF EXISTS inventory_svc.reservations_held_expires_idx;
ALTER INDEX inventory_svc.reservations_held_expires_v2_idx RENAME TO reservations_held_expires_idx;
COMMENT ON INDEX inventory_svc.reservations_held_expires_idx IS
    '过期预占扫描专用。谓词中的 quantity > 0 恒真（CHECK 约束），用于让按 order_id 的查询不误选本索引；见 0018';

-- 与 0004 相同，只改 WHERE：clock_timestamp() → now()，并带上索引谓词里的 quantity > 0
CREATE OR REPLACE PROCEDURE inventory_svc.release_expired_reservations(INOUT p_released int DEFAULT 0, p_batch int DEFAULT 100)
LANGUAGE plpgsql AS $$
DECLARE
    v_order uuid;
BEGIN
    p_released := 0;
    LOOP
        SELECT order_id INTO v_order
        FROM inventory_svc.reservations
        WHERE status = 'held' AND quantity > 0          -- 与 reservations_held_expires_idx 的谓词一致
          AND expires_at < now()                         -- STABLE：可作为索引条件
        LIMIT 1
        FOR UPDATE SKIP LOCKED;
        EXIT WHEN NOT FOUND;
        p_released := p_released + inventory_svc.release_reservation(v_order, 'expired');
        IF p_released % p_batch = 0 THEN
            COMMIT;                                     -- 分批提交；新事务的 now() 随之前进
        END IF;
    END LOOP;
END
$$;

ANALYZE inventory_svc.warehouses, inventory_svc.stock;
