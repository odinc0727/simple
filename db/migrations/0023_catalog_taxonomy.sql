-- =============================================================================
-- 0023 商品类目树 + 品牌列（为“接近真实电商”的数据集与按类目浏览做准备）
-- =============================================================================
-- 之前 catalog.products.category 是自由文本（演示种子只有 peripheral / display / audio / accessory 四个值），
-- 没有层级，也就无法“点一级类目看所有子类目商品”。这里引入两级类目树：
--   一级：数码 / 服饰 / 生鲜 / 家居 / 美妆个护 / 食品饮料 / 母婴 / 图书
--   二级：叶子类目，products.category 只引用叶子（外键保证不会写入不存在的类目）
-- 0008 的四个旧类目编码原样保留并挂到“数码”下，现有种子、e2e、smoke 不受影响。
-- 类目属于参考数据（和枚举一样随 schema 发布），所以放在迁移里；数据集生成器（tools/seed）只引用这里的编码，
-- scripts/tests/test_seed_gen.py 会校验两边一致。
--
-- 文档：
--   外键            https://www.postgresql.org/docs/19/ddl-constraints.html#DDL-CONSTRAINTS-FK
--   ALTER TABLE ADD COLUMN（无默认值只改目录，不重写表）https://www.postgresql.org/docs/19/sql-altertable.html
-- =============================================================================
SET ROLE app_owner;

CREATE TABLE catalog.categories (
    code        text PRIMARY KEY,
    parent_code text REFERENCES catalog.categories (code),
    name        text NOT NULL,
    sort        int  NOT NULL DEFAULT 0,
    -- 一级类目 parent_code 为空；只允许两级（叶子的父节点必须是一级），由下面的数据与外键共同保证
    CHECK (parent_code IS DISTINCT FROM code)
);
CREATE INDEX categories_parent_idx ON catalog.categories (parent_code, sort);
COMMENT ON TABLE catalog.categories IS '两级商品类目树；products.category 引用叶子编码。见 0023';

INSERT INTO catalog.categories (code, parent_code, name, sort) VALUES
 ('digital', NULL, '数码',     10), ('apparel', NULL, '服饰',     20), ('fresh', NULL, '生鲜', 30),
 ('home',    NULL, '家居',     40), ('beauty',  NULL, '美妆个护', 50), ('food',  NULL, '食品饮料', 60),
 ('baby',    NULL, '母婴',     70), ('book',    NULL, '图书',     80),
 -- 数码（含 0008 的 4 个旧编码）
 ('phone','digital','手机',1), ('earphone','digital','耳机',2), ('tablet','digital','平板电脑',3),
 ('laptop','digital','笔记本电脑',4), ('watch','digital','智能手表',5), ('charger','digital','充电配件',6),
 ('peripheral','digital','键鼠外设',7), ('display','digital','显示器',8), ('audio','digital','音箱音响',9),
 ('accessory','digital','数码配件',10),
 -- 服饰
 ('tshirt','apparel','T恤',1), ('dress','apparel','连衣裙',2), ('sneaker','apparel','运动鞋',3),
 ('downcoat','apparel','羽绒服',4), ('jeans','apparel','牛仔裤',5), ('socks','apparel','袜子内衣',6),
 -- 生鲜
 ('fruit','fresh','水果',1), ('vegetable','fresh','蔬菜',2), ('meat','fresh','肉禽',3),
 ('seafood','fresh','海鲜水产',4), ('dairy','fresh','乳品',5), ('egg','fresh','蛋品',6),
 -- 家居
 ('bedding','home','床上用品',1), ('storage','home','收纳整理',2), ('cookware','home','厨具',3),
 ('lighting','home','灯具',4), ('cleaning','home','清洁用品',5), ('furniture','home','家具',6),
 -- 美妆个护
 ('skincare','beauty','护肤',1), ('makeup','beauty','彩妆',2), ('haircare','beauty','洗发护发',3),
 -- 食品饮料
 ('snack','food','休闲零食',1), ('drink','food','饮料',2), ('grain','food','粮油调味',3), ('coffee','food','咖啡茶饮',4),
 -- 母婴
 ('diaper','baby','纸尿裤',1), ('formula','baby','奶粉',2), ('toy','baby','玩具',3),
 -- 图书
 ('literature','book','文学小说',1), ('children','book','童书',2), ('textbook','book','教辅',3);

-- 品牌：可空（旧种子没有品牌）。生成数据集时填写
ALTER TABLE catalog.products ADD COLUMN brand text;

-- products.category → 叶子类目。旧数据只有 0008 的四个编码，均已在上面插入，校验必然通过
ALTER TABLE catalog.products
    ADD CONSTRAINT products_category_fk FOREIGN KEY (category) REFERENCES catalog.categories (code);

RESET ROLE;
GRANT SELECT ON catalog.categories TO bff_reader, analyst_ro;
