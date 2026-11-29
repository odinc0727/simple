// =============================================================================
// 压测样本：从 e2e/loadtest/data/hot.json（e2e/seed/seed-load.sh 按真实数据集导出）按热度抽商品与客户。
//   products  [id, 历史销量, 价格(分)]   → 按销量加权抽样：热卖品更常被买（Zipf 长尾）
//   customers [id, 历史订单数(封顶 30), 经度, 纬度] → 按订单数加权；收货坐标用客户自己的地址
//   keywords  搜索词；categories 类目编码
// 没有数据文件（只跑了种子、未加载数据集）时退回 0008/0010 的固定种子，脚本照常可用。
// SharedArray：所有 VU 共享一份只读数据 https://grafana.com/docs/k6/latest/javascript-api/k6-data/sharedarray/
// open()：只能在 init 阶段调用，路径相对于脚本 https://grafana.com/docs/k6/latest/javascript-api/init-context/open/
// =============================================================================
import { SharedArray } from 'k6/data';

const PATH = __ENV.HOT_DATA || '../data/hot.json';
function load() {
  try {
    return JSON.parse(open(PATH));
  } catch (e) {
    return null;
  }
}
const SEED_PRODUCTS = [
  ['019abb00-0000-7000-8000-000000000101', 1, 39900], ['019abb00-0000-7000-8000-000000000102', 1, 12900],
  ['019abb00-0000-7000-8000-000000000103', 1, 159900], ['019abb00-0000-7000-8000-000000000104', 1, 89900],
  ['019abb00-0000-7000-8000-000000000105', 1, 3900],
];
const SEED_PLACES = [[121.47, 31.23], [116.40, 39.90], [114.06, 22.54], [120.15, 30.27]];

// 每项附加累计权重，抽样时二分查找
function withCum(rows, weightIdx) {
  let s = 0;
  return rows.map((r) => { s += r[weightIdx]; return r.concat([s]); });
}
export const products = new SharedArray('hot-products', () => {
  const d = load();
  return withCum(d && d.products && d.products.length ? d.products : SEED_PRODUCTS, 1);
});
export const customers = new SharedArray('hot-customers', () => {
  const d = load();
  if (d && d.customers && d.customers.length) return withCum(d.customers, 1);
  // 0010 的 5000 个压测客户，等权，坐标轮流取 4 个城市
  const out = [];
  for (let n = 1; n <= 5000; n++) {
    const [lon, lat] = SEED_PLACES[n % SEED_PLACES.length];
    out.push([`019abb01-0000-7000-8000-${n.toString(16).padStart(12, '0')}`, 1, lon, lat]);
  }
  return withCum(out, 1);
});
export const keywords = new SharedArray('keywords', () => {
  const d = load();
  return d && d.keywords && d.keywords.length ? d.keywords : ['键盘', '鼠标', '耳机', '显示器', '数据线'];
});
export const categories = new SharedArray('categories', () => {
  const d = load();
  return d && d.categories && d.categories.length ? d.categories : ['peripheral', 'display', 'audio', 'accessory'];
});
export const fromDataset = products.length > SEED_PRODUCTS.length;

export function weighted(arr) {
  const total = arr[arr.length - 1][arr[0].length - 1];
  const x = Math.random() * total;
  let lo = 0, hi = arr.length - 1;
  while (lo < hi) {
    const mid = (lo + hi) >> 1;
    if (arr[mid][arr[mid].length - 1] < x) lo = mid + 1; else hi = mid;
  }
  return arr[lo];
}
export const pick = (a) => a[Math.floor(Math.random() * a.length)];

// 一个购物车：1~3 行、不重复；单价 >= 1000 元的商品只买 1 件（与历史数据的购买习惯一致，也避免触发风控金额阈值）
export function cart() {
  const lines = 1 + Math.floor(Math.random() * 3);
  const items = [];
  const used = new Set();
  for (let i = 0; i < lines; i++) {
    const p = weighted(products);
    if (used.has(p[0])) continue;
    used.add(p[0]);
    const qty = p[2] >= 100000 ? 1 : 1 + Math.floor(Math.random() * 2);
    items.push({ id: p[0], qty });
  }
  return items;
}
