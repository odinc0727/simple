// =============================================================================
// k6 压测脚本：经 Gateway API 入口网关 → APISIX 压 GraphQL BFF（集群内运行，见 deploy/k8s/loadtest/k6-job.yaml）
// =============================================================================
// 流量构成（客户、商品、搜索词都从真实数据集按热度抽样，见 loadtest/lib/hot.js）：
//   25% 类目分页列表、20% 商品名搜索、15% 商品详情 + 相似推荐、
//   30% 我的订单（其中 1/3 再打开最近一单的详情 + 时间线）、10% 下单（写）
//   -e WRITE_RATIO=1 时全部是下单（RATE 就是“每秒下单数”），读请求按上面的相对比例分摊剩下的 1 - WRITE_RATIO
// 认证：带 x-loadtest-key 头 → 命中 APISIX 的 graphql-loadtest 路由（消费者 loadtest），
//       不受按 IP 的 limit-req / limit-count 限流（否则同一个 Pod IP 很快被限到 20 rps）。
//       不带该头（-e LOADTEST_KEY=）时走普通路由，可用来观察网关限流（429）。
// 运行：
//   compose：docker compose -f deploy/compose/compose.yaml --profile load run --rm \
//              -e BASE_URL=http://bff:4000 k6 run /scripts/graphql.js
//   k8s：    kustomize build --load-restrictor LoadRestrictionsNone deploy/k8s/loadtest | kubectl apply -f -
// 参数：-e RATE=200 -e DURATION=60s -e BASE_URL=... -e LOADTEST_KEY=... -e WRITE_RATIO=0.1
// 文档：https://grafana.com/docs/k6/latest/using-k6/scenarios/executors/constant-arrival-rate/
// =============================================================================
import http from 'k6/http';
import { check } from 'k6';
import { Counter } from 'k6/metrics';
import { cart, categories, customers, keywords, pick, products, weighted } from './lib/hot.js';

// 默认目标：Istio 为 Gateway simple-ingress 生成的 Service（与宿主机 127.0.0.1:18080 走同一条链路：入口网关 → APISIX）。
//   APISIX Service 现在只接收网格内 mTLS（PeerAuthentication STRICT），不带 sidecar 的 k6 不能再直接访问 apisix.gateway:9080。
const BASE = __ENV.BASE_URL || 'http://simple-ingress-istio.gateway';
// 没有默认值（仓库里不放密钥）：K8S Job 从 Secret 注入；compose 直接压 bff 时不需要（不经 APISIX）
const KEY = __ENV.LOADTEST_KEY || '';
// 下单（写）占比，默认 10%（与改造前的固定比例相同）
const WRITE_RATIO = Number(__ENV.WRITE_RATIO ?? 0.1);
const gatewayLimited = new Counter('gateway_rate_limited');
const bizErrors = new Counter('graphql_business_errors');

export const options = {
  scenarios: {
    mixed: {
      executor: 'constant-arrival-rate',
      rate: Number(__ENV.RATE || 100),
      timeUnit: '1s',
      duration: __ENV.DURATION || '30s',
      preAllocatedVUs: 50,
      maxVUs: 300,
    },
  },
  thresholds: {
    'http_req_failed{expected_response:true}': ['rate<0.01'],
    'http_req_duration{op:products}': ['p(95)<300'],
    'http_req_duration{op:search}': ['p(95)<300'],
    'http_req_duration{op:product}': ['p(95)<300'],
    'http_req_duration{op:myOrders}': ['p(95)<300'],
    'http_req_duration{op:order}': ['p(95)<300'],
    'http_req_duration{op:placeOrder}': ['p(95)<500'],
  },
};

function gql(op, customer, query, variables) {
  const headers = { 'Content-Type': 'application/json', 'x-customer-id': customer };
  if (KEY) headers['x-loadtest-key'] = KEY;
  const res = http.post(`${BASE}/graphql`, JSON.stringify({ query, variables }), {
    headers,
    tags: { op },
    // 429 = 网关限流，是“预期内”的拒绝，不计入 http_req_failed
    responseCallback: http.expectedStatuses(200, 429),
  });
  if (res.status === 429) { gatewayLimited.add(1); return null; }
  const ok = check(res, { [`${op} 200 without errors`]: (r) => r.status === 200 && !r.json('errors') });
  if (!ok && res.status === 200) bizErrors.add(1, { code: String(res.json('errors.0.extensions.code')) });
  return ok ? res.json('data') : null;
}

export default function () {
  const c = weighted(customers);
  if (Math.random() < WRITE_RATIO) {
    gql('placeOrder', c[0], 'mutation($i: PlaceOrderInput!) { placeOrder(input: $i) { id status } }', {
      i: { items: cart().map((x) => ({ productId: x.id, quantity: x.qty })), shipToLon: c[2], shipToLat: c[3] },
    });
    return;
  }
  // 读：在 [0, 0.9) 上取值，沿用原来的分段（25% / 20% / 15% / 30%，相对比例不变）
  const r = Math.random() * 0.9;
  if (r < 0.25) {
    // 类目列表：一半看第一页，一半接着翻第二页（键集分页 after = 上一页最后一个 sku）
    const cat = pick(categories);
    const d = gql('products', c[0], 'query($c: String, $a: String) { products(category: $c, after: $a, limit: 20) { sku available } }', { c: cat });
    const page = d && d.products;
    if (page && page.length === 20 && Math.random() < 0.5) {
      gql('products', c[0], 'query($c: String, $a: String) { products(category: $c, after: $a, limit: 20) { sku available } }',
        { c: cat, a: page[19].sku });
    }
  } else if (r < 0.45) {
    gql('search', c[0], 'query($q: String!) { searchProducts(query: $q, limit: 20) { sku name available } }', { q: pick(keywords) });
  } else if (r < 0.60) {
    gql('product', c[0], 'query($id: ID!) { product(id: $id) { sku available similar(limit: 5) { sku } } }', { id: weighted(products)[0] });
  } else {
    const d = gql('myOrders', c[0], '{ myOrders(limit: 10) { id status totalCents } }');
    const list = d && d.myOrders;
    if (list && list.length && Math.random() < 1 / 3) {
      gql('order', c[0], 'query($id: ID!) { order(id: $id) { status items { productId quantity } timeline { toStatus changedAt } } }',
        { id: list[0].id });
    }
  }
}
