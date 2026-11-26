-- =============================================================================
-- 0024 商品搜索走二元组（bigram）GIN 索引；类目列表页走 (category, sku) 索引
-- =============================================================================
-- 一、搜索：catalog.products.name ILIKE '%关键词%'
-- 证据（真实规模数据集 medium：2 万 SKU / 60 万订单，k6 graphql.js 100/s × 120s 混合读，基线轮 b0）：
--   - pg_stat_statements：searchProducts 语句 2,385 次，平均 22.78 ms，每次 508 个共享缓冲区，合计 54 s；
--   - pg_stat_user_tables：catalog.products seq_scan 1,239 次，seq_tup_read 2,480 万；
--   - 逐个跑 k6 用到的 307 个关键词（EXPLAIN ANALYZE，热缓存）：平均 6.16 ms，最慢 15.16 ms，
--     157 个是整表顺序扫描（命中少的词：要扫完 2 万行才凑不满一页），其余沿 sku 索引边走边过滤。
-- 为什么不用 pg_trgm：pg_trgm 从 LIKE 模式里只能抽出“连续 3 个字符”的三元组，中文搜索词一半是 2 个字
--   （手机、耳机、鼠标、大米……，k6 词表 307 个里 150 个），这些词抽不出任何三元组，GIN 帮不上。
--   事务内建 gin_trgm_ops 索引实测：3 字以上的词平均 6.54 → 1.11 ms，2 字词 5.75 → 5.74 ms（仍是顺序扫描）。
--   https://www.postgresql.org/docs/19/pgtrgm.html#PGTRGM-INDEX
-- 做法（与 pg_bigm 扩展同思路，但只用内置功能）：把名字拆成所有相邻 2 字符的集合（text[]），
--   在这个表达式上建 GIN（数组默认 array_ops，支持 @> 包含）；查询时“名字的二元组 ⊇ 关键词的二元组”
--   先用索引筛出候选，再用原 ILIKE 精确复核（二元组都在不代表顺序相邻，所以 ILIKE 不能省）。
--   https://www.postgresql.org/docs/19/gin.html
--   https://www.postgresql.org/docs/19/indexes-expressional.html
--   https://www.postgresql.org/docs/19/functions-array.html （@> 运算符）
-- 事务内建索引 + 同一批 307 个词实测：平均 6.16 → 0.19 ms，p95 10.75 → 0.33 ms，最慢 15.16 → 0.80 ms，
--   平均缓冲区 273 → 105，307 个全部走该索引；索引 928 kB，建索引约 1 s（2 万行）。
-- 约束：
--   - 关键词只有 1 个字符时没有二元组（空数组 @> 任何数组都为真），BFF 对 1 字符关键词不加这个条件，
--     仍走原来的 ILIKE（见 services/bff/src/resolvers.ts）。
--   - lower() 让二元组与 ILIKE 的大小写不敏感一致（英文型号 USB-C / iPhone 之类）。
--   - 函数必须 IMMUTABLE 才能建表达式索引；只依赖入参，满足条件。
--
-- 二、类目列表页：WHERE active AND category = $1 AND sku > $after ORDER BY sku LIMIT n
-- 证据：b0 轮缓存未命中 1,507 次，平均 2.05 ms，每次 249 个缓冲区；计划是沿 products_sku_key 走、按类目过滤：
--   最小叶子类目 furniture（236 个在售）首页 Rows Removed by Filter: 1,719，往后翻一页 2,074。
--   事务内建 (category, sku) WHERE active 后同一首页：商品部分 46 → 14 个缓冲区，0.29 → 0.08 ms（热缓存），
--   计划变为 Index Scan using (category, sku)，直接按 sku 顺序读出本类目的 20 行。
--   注意：category = ANY(数组) 时规划器不会用它做有序扫描（实测仍走 sku 索引），所以 BFF 对“叶子类目”
--   改用等值条件；一级类目（展开成多个叶子）在售商品占比高，沿 sku 索引过滤代价小（数码首页只过滤 116 行），不变。
--   https://www.postgresql.org/docs/19/indexes-ordering.html
-- 同时删除 0003 的 products_category_price_idx (category, price_cents)：仓库里没有任何按类目+价格的查询，
--   真实数据 b0 轮 pg_stat_user_indexes.idx_scan = 0；新索引覆盖了“按类目过滤”的需求。
-- =============================================================================
SET ROLE app_owner;

CREATE OR REPLACE FUNCTION catalog.name_bigrams(t text) RETURNS text[]
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $$
    SELECT coalesce(array_agg(DISTINCT substr(lower(t), i, 2)), '{}')
    FROM generate_series(1, char_length(t) - 1) AS i
$$;
COMMENT ON FUNCTION catalog.name_bigrams(text) IS '商品名 → 相邻 2 字符集合（小写），供搜索 GIN 索引与 @> 预筛选，见 0024';
GRANT EXECUTE ON FUNCTION catalog.name_bigrams(text) TO bff_reader, analyst_ro;

CREATE INDEX IF NOT EXISTS products_name_bigram_idx
    ON catalog.products USING gin (catalog.name_bigrams(name)) WHERE active;

CREATE INDEX IF NOT EXISTS products_category_sku_idx
    ON catalog.products (category, sku) WHERE active;
DROP INDEX IF EXISTS catalog.products_category_price_idx;

-- 表达式索引需要 ANALYZE 才有 name_bigrams(name) 的统计信息（@> 选择率估算依赖它）
ANALYZE catalog.products;
