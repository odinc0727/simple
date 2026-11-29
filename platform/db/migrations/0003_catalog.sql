-- =============================================================================
-- 0003 catalog：客户与商品
-- =============================================================================
-- 用到的特性：
--   UUIDv7 主键 uuidv7()     https://www.postgresql.org/docs/current/functions-uuid.html
--   PostGIS geography        https://postgis.net/docs/using_postgis_dbmanagement.html#PostGIS_Geography
--   pgvector vector + HNSW   https://github.com/pgvector/pgvector#hnsw
--   CHECK / UNIQUE 约束       https://www.postgresql.org/docs/current/ddl-constraints.html
-- =============================================================================
SET ROLE app_owner;

CREATE TABLE catalog.customers (
    id          uuid PRIMARY KEY DEFAULT uuidv7(),
    email       text        NOT NULL UNIQUE CHECK (email ~ '^[^@\s]+@[^@\s]+$'),
    name        text        NOT NULL,
    tier        text        NOT NULL DEFAULT 'normal' CHECK (tier IN ('normal','vip')),
    -- 默认收货地址坐标（WGS84 经纬度）。geography 类型的距离计算单位是米。
    home        geography(Point, 4326),
    created_at  timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at  timestamptz NOT NULL DEFAULT clock_timestamp()
);
COMMENT ON TABLE catalog.customers IS '客户。email 为敏感列，analyst_ro 无权读取（列级权限）';

CREATE TABLE catalog.products (
    id           uuid PRIMARY KEY DEFAULT uuidv7(),
    sku          text        NOT NULL UNIQUE,
    name         text        NOT NULL,
    category     text        NOT NULL,
    price_cents  bigint      NOT NULL CHECK (price_cents > 0),
    active       boolean     NOT NULL DEFAULT true,
    -- 商品语义向量（演示用 8 维；真实场景一般 384/768/1536 维，由 embedding 模型生成）
    embedding    vector(8),
    created_at   timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at   timestamptz NOT NULL DEFAULT clock_timestamp()
);
-- 联合索引：类目内按价格排序/筛选；部分索引只覆盖在售商品
CREATE INDEX products_category_price_idx ON catalog.products (category, price_cents) WHERE active;
-- 向量索引：HNSW + 余弦距离（<=> 运算符）
CREATE INDEX products_embedding_hnsw_idx ON catalog.products USING hnsw (embedding vector_cosine_ops);

CREATE TRIGGER customers_set_updated_at BEFORE UPDATE ON catalog.customers
    FOR EACH ROW EXECUTE FUNCTION ops.tg_set_updated_at();
CREATE TRIGGER products_set_updated_at BEFORE UPDATE ON catalog.products
    FOR EACH ROW EXECUTE FUNCTION ops.tg_set_updated_at();

-- 相似商品召回：按向量余弦距离取最近的 k 个在售商品（排除自身）
-- STABLE：同一语句内结果不变，便于优化器内联/缓存
CREATE OR REPLACE FUNCTION catalog.similar_products(p_product_id uuid, p_k int DEFAULT 5)
RETURNS TABLE (product_id uuid, sku text, name text, distance double precision)
LANGUAGE sql STABLE AS $$
    SELECT p.id, p.sku, p.name, p.embedding <=> src.embedding AS distance
    FROM catalog.products src
    JOIN catalog.products p ON p.id <> src.id AND p.active
    WHERE src.id = p_product_id
    ORDER BY p.embedding <=> src.embedding
    LIMIT p_k;
$$;
COMMENT ON FUNCTION catalog.similar_products(uuid, int) IS 'pgvector 余弦距离相似商品召回';
