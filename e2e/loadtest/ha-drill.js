// =============================================================================
// k6：高可用故障演练期间的持续负载（e2e/drills/ha-drill.py 调用，compose 与 K8S 共用；一般不单独运行）
// =============================================================================
// 与 order.js 的区别：
//   - 只下单（写路径：order → PostgreSQL 主库 → outbox → RabbitMQ / Kafka），外加每 5 次一次 BFF 商品查询（Redis 读缓存路径）
//   - 每个请求带唯一 Idempotency-Key（经 Redis 快速路径）
//   - 请求超时 5s：故障切换期间卡住的请求按失败计，而不是等 k6 默认的 60s
//   - 不设阈值：失败是演练要测量的对象，由 ha-drill.py 从 --out json 的逐请求数据统计失败数与失败时间窗
// 参数：-e RATE=20 -e DURATION=120s -e BASE_URL=http://order:8080 -e BFF_URL=http://bff:4000
// 文档：JSON 输出 https://grafana.com/docs/k6/latest/results-output/real-time/json/
//       请求参数 timeout https://grafana.com/docs/k6/latest/javascript-api/k6-http/params/
// =============================================================================
import http from 'k6/http';
import exec from 'k6/execution';

const BASE = __ENV.BASE_URL || 'http://order:8080';
const BFF = __ENV.BFF_URL || 'http://bff:4000';
const RUN = __ENV.RUN_ID || `${Date.now()}`;
const PRODUCTS = [
  '019abb00-0000-7000-8000-000000000101', '019abb00-0000-7000-8000-000000000102',
  '019abb00-0000-7000-8000-000000000103', '019abb00-0000-7000-8000-000000000104',
  '019abb00-0000-7000-8000-000000000105',
];
const PLACES = [[121.47, 31.23], [116.40, 39.90], [114.06, 22.54], [120.15, 30.27]];
const pick = (a) => a[Math.floor(Math.random() * a.length)];

export const options = {
  scenarios: {
    drill: {
      executor: 'constant-arrival-rate',
      rate: Number(__ENV.RATE || 20),
      timeUnit: '1s',
      duration: __ENV.DURATION || '120s',
      preAllocatedVUs: 40,
      maxVUs: 200,
    },
  },
  summaryTrendStats: ['avg', 'p(95)', 'p(99)', 'max'],
};

export default function () {
  const n = exec.scenario.iterationInTest;
  if (n % 5 === 4) {
    http.post(`${BFF}/graphql`, JSON.stringify({ query: '{ products { sku available } }' }), {
      headers: { 'Content-Type': 'application/json' }, timeout: '5s', tags: { name: 'bff products', kind: 'read' },
    });
    return;
  }
  // 5000 个压测客户分摊“每客户每分钟 30 单”的业务配额（platform/db/migrations/0010_seed_loadtest.sql）
  const customer = `019abb01-0000-7000-8000-${(1 + Math.floor(Math.random() * 5000)).toString(16).padStart(12, '0')}`;
  const [lon, lat] = pick(PLACES);
  http.post(`${BASE}/v1/orders`, JSON.stringify({
    customer_id: customer, items: [{ product_id: pick(PRODUCTS), quantity: 1 }], ship_to: { lon, lat },
  }), {
    headers: { 'Content-Type': 'application/json', 'Idempotency-Key': `drill-${RUN}-${n}` },
    responseCallback: http.expectedStatuses(201, 429),
    timeout: '5s',
    tags: { name: 'POST /v1/orders', kind: 'write' },
  });
}
