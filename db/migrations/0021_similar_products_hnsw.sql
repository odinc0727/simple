-- =============================================================================
-- 0021 相似商品召回真正用上 HNSW 向量索引
-- =============================================================================
-- 原实现（0003）：
--     FROM catalog.products src JOIN catalog.products p ON p.id <> src.id AND p.active
--     WHERE src.id = p_product_id ORDER BY p.embedding <=> src.embedding LIMIT p_k
-- 查询向量来自 JOIN 另一侧的列（src.embedding），对 p 而言不是常量/参数，pgvector 的 HNSW 索引无法提供
-- “按距离排序”的扫描，只能 Seq Scan + 计算全部距离 + top-N 排序，耗时随商品数线性增长。
-- 证据：现网 5 个商品时计划为 Seq Scan on products + Sort（行数少，本身无所谓）；
--       在回滚事务里插入 5 万个合成商品后实测：Seq Scan 50,005 行 + top-N heapsort，17.1 ms，915 buffers；
--       改写后：Index Scan using products_embedding_hnsw_idx，Order By: (embedding <=> $1)，约 0.7 ms。
--       数字与复现步骤见 docs/db-performance.md。
--
-- 改法：PL/pgSQL 先取出源商品向量放进变量，ORDER BY p.embedding <=> v_query —— 变量在计划里是参数，
-- 满足索引排序扫描的要求（ORDER BY 距离 + LIMIT）。行数很少时规划器仍会选顺序扫描（5 个商品时实测如此），这是对的。
--
-- 过滤与召回：HNSW 先按距离取候选（hnsw.ef_search，默认 40），再执行 WHERE active AND id <> 源商品。
-- 过滤掉的多了，返回行数会少于 LIMIT（合成数据 5% 在售时实测：要 20 条只回 5 条）。
-- pgvector 0.8 起的迭代索引扫描会在不够时继续取候选；这里用 strict_order，结果仍严格按距离排序。
-- 同一实验开启后返回 20 条。函数级 SET 只在本函数执行期间生效。
--
-- 语义变化：HNSW 是近似最近邻（ANN），大数据量时召回率略低于 100%（这正是建 HNSW 索引的初衷）；
-- embedding 为 NULL 的商品不在索引里，不再以 NULL 距离出现在结果末尾。
-- 源商品不存在或没有 embedding 时返回空集（与原实现一致）。
--
-- 文档：
--   pgvector HNSW            https://github.com/pgvector/pgvector#hnsw
--   pgvector 过滤与迭代扫描   https://github.com/pgvector/pgvector#iterative-index-scans
--   索引与 ORDER BY          https://www.postgresql.org/docs/19/indexes-ordering.html
--   CREATE FUNCTION ... SET  https://www.postgresql.org/docs/19/sql-createfunction.html
--   PL/pgSQL 计划缓存与参数  https://www.postgresql.org/docs/19/plpgsql-implementation.html#PLPGSQL-PLAN-CACHING
-- =============================================================================
-- hnsw.iterative_scan 是 vector 扩展库定义的参数。库还没被本会话加载时它只是“占位参数”，
-- 非超级用户（app_owner）不能在 CREATE FUNCTION ... SET 里设置占位参数（permission denied to set parameter）。
-- 先以迁移用户（超级用户）LOAD 扩展库，参数被正式注册为普通用户可设的 USERSET 参数后再切到 app_owner。
--   LOAD：https://www.postgresql.org/docs/19/sql-load.html
LOAD 'vector';
SET ROLE app_owner;

-- 签名与返回列不变（CREATE OR REPLACE 保留 recommendation_svc / bff_reader 的 EXECUTE 授权）；
-- 语言从 sql 改为 plpgsql 允许 CREATE OR REPLACE（返回类型相同即可）
CREATE OR REPLACE FUNCTION catalog.similar_products(p_product_id uuid, p_k int DEFAULT 5)
RETURNS TABLE (product_id uuid, sku text, name text, distance double precision)
LANGUAGE plpgsql STABLE
SET hnsw.iterative_scan = strict_order
AS $$
#variable_conflict use_column
DECLARE
    v_query vector;
BEGIN
    SELECT s.embedding INTO v_query FROM catalog.products s WHERE s.id = p_product_id;
    IF v_query IS NULL THEN
        RETURN;                                          -- 源商品不存在或没有向量
    END IF;
    RETURN QUERY
        SELECT p.id, p.sku, p.name, p.embedding <=> v_query
          FROM catalog.products p
         WHERE p.active AND p.id <> p_product_id
         ORDER BY p.embedding <=> v_query                -- 参数化的查询向量：HNSW 可提供排序扫描
         LIMIT p_k;
END
$$;
COMMENT ON FUNCTION catalog.similar_products(uuid, int) IS
    'pgvector 余弦距离相似商品召回（HNSW + strict_order 迭代扫描）；见 0021';
