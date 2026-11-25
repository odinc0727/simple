// =============================================================================
// k6 压测脚本：经 APISIX 网关压 GraphQL BFF（集群内运行，见 deploy/k8s/loadtest/k6-job.yaml）
// =============================================================================
// 流量构成：60% 商品列表 + 相似推荐（读）、30% 我的订单（读）、10% 下单（写）
// 认证：带 x-loadtest-key 头 → 命中 APISIX 的 graphql-loadtest 路由（消费者 loadtest），
//       不受按 IP 的 limit-req / limit-count 限流（否则同一个 Pod IP 很快被限到 20 rps）。
//       不带该头（-e LOADTEST_KEY=）时走普通路由，可用来观察网关限流（429）。
// 运行：
//   compose：docker compose -f deploy/compose/compose.yaml --profile load run --rm \
//              -e BASE_URL=http://bff:4000 k6 run /scripts/graphql.js
//   k8s：    kustomize build --load-restrictor LoadRestrictionsNone deploy/k8s/loadtest | kubectl apply -f -
// 参数：-e RATE=200 -e DURATION=60s -e BASE_URL=... -e LOADTEST_KEY=...
// 文档：https://grafana.com/docs/k6/latest/using-k6/scenarios/executors/constant-arrival-rate/
// =============================================================================
import http from 'k6/http';
import { check } from 'k6';
import { Counter } from 'k6/metrics';

const BASE = __ENV.BASE_URL || 'http://apisix.gateway:9080';
// 没有默认值（仓库里不放密钥）：K8S Job 从 Secret 注入；compose 直接压 bff 时不需要（不经 APISIX）
const KEY = __ENV.LOADTEST_KEY || '';
const PRODUCTS = [
  '019abb00-0000-7000-8000-000000000101', '019abb00-0000-7000-8000-000000000102',
  '019abb00-0000-7000-8000-000000000104', '019abb00-0000-7000-8000-000000000105',
];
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
    'http_req_duration{op:placeOrder}': ['p(95)<500'],
  },
};

const pick = (a) => a[Math.floor(Math.random() * a.length)];
const customer = () => `019abb01-0000-7000-8000-${(1 + Math.floor(Math.random() * 5000)).toString(16).padStart(12, '0')}`;

function gql(op, query, variables) {
  const headers = { 'Content-Type': 'application/json', 'x-customer-id': customer() };
  if (KEY) headers['x-loadtest-key'] = KEY;
  const res = http.post(`${BASE}/graphql`, JSON.stringify({ query, variables }), {
    headers,
    tags: { op },
    // 429 = 网关限流，是“预期内”的拒绝，不计入 http_req_failed
    responseCallback: http.expectedStatuses(200, 429),
  });
  if (res.status === 429) { gatewayLimited.add(1); return; }
  const ok = check(res, { [`${op} 200 without errors`]: (r) => r.status === 200 && !r.json('errors') });
  if (!ok && res.status === 200) bizErrors.add(1, { code: String(res.json('errors.0.extensions.code')) });
}

export default function () {
  const r = Math.random();
  if (r < 0.6) {
    gql('products', '{ products { sku available similar(limit: 2) { sku } } }');
  } else if (r < 0.9) {
    gql('myOrders', '{ myOrders(limit: 5) { id status totalCents } }');
  } else {
    gql('placeOrder', 'mutation($i: PlaceOrderInput!) { placeOrder(input: $i) { id status } }', {
      i: { items: [{ productId: pick(PRODUCTS), quantity: 1 }], shipToLon: 121.47, shipToLat: 31.23 },
    });
  }
}
