// =============================================================================
// k6 压测脚本：下单 + 查询（HTTP/JSON 入口）
// =============================================================================
// 运行（容器中，不需要宿主机安装 k6）：
//   docker compose -f deploy/compose/compose.yaml --profile load run --rm k6 run /scripts/order.js
//   覆盖参数：-e RATE=200 -e DURATION=60s -e BASE_URL=http://order:8080
//
// k6 文档：
//   场景与 executor（constant-arrival-rate 适合测吞吐/延迟）：https://grafana.com/docs/k6/latest/using-k6/scenarios/executors/constant-arrival-rate/
//   阈值（不达标时 k6 以非 0 退出，可用于 CI）：https://grafana.com/docs/k6/latest/using-k6/thresholds/
//   自定义指标：https://grafana.com/docs/k6/latest/using-k6/metrics/create-custom-metrics/
// =============================================================================
import http from 'k6/http';
import { check } from 'k6';
import { Counter, Trend } from 'k6/metrics';
import { cart, customers, pick, weighted } from './lib/hot.js';

const BASE = __ENV.BASE_URL || 'http://order:8080';
const CUSTOMERS = ['019abb00-0000-7000-8000-000000000001', '019abb00-0000-7000-8000-000000000002'];

const degraded = new Counter('orders_pricing_degraded');
const quotaRejected = new Counter('orders_quota_rejected');
const placeLatency = new Trend('order_place_latency', true);

export const options = {
  scenarios: {
    place_orders: {
      executor: 'constant-arrival-rate',
      rate: Number(__ENV.RATE || 50),          // 每秒请求数
      timeUnit: '1s',
      duration: __ENV.DURATION || '30s',
      preAllocatedVUs: 50,
      maxVUs: 400,
    },
  },
  thresholds: {
    // 5xx 比例 < 1%；429（业务配额限流）不计入失败
    'http_req_failed{expected_response:true}': ['rate<0.01'],
    checks: ['rate>0.99'],
    order_place_latency: ['p(95)<500', 'p(99)<1000'],
  },
};

export default function () {
  // 客户与商品从真实数据集按热度抽样（e2e/loadtest/lib/hot.js；没有数据集时退回固定种子）；收货地址 = 客户自己的坐标，
  //   最近仓库因此分散到全国各仓。想观察业务配额限流（HTTP 429）时，加 -e FIXED_CUSTOMER=1 只用 2 个种子客户
  const c = weighted(customers);
  const customer = __ENV.FIXED_CUSTOMER ? pick(CUSTOMERS) : c[0];
  const [lon, lat] = [c[2], c[3]];
  const items = cart().map((x) => ({ product_id: x.id, quantity: x.qty }));
  const res = http.post(`${BASE}/v1/orders`, JSON.stringify({ customer_id: customer, items, ship_to: { lon, lat } }), {
    headers: { 'Content-Type': 'application/json' },
    responseCallback: http.expectedStatuses(201, 429),
    tags: { name: 'POST /v1/orders' },
  });
  placeLatency.add(res.timings.duration);
  if (res.status === 429) {
    quotaRejected.add(1);
    return;
  }
  const ok = check(res, { 'order created': (r) => r.status === 201 });
  // 失败样本必须带状态码 / 响应体 / 追踪 ID，才能和 order、inventory、Tempo 对上，而不是只看到 checks 计数。
  // k6 console 会进 stdout：https://grafana.com/docs/k6/latest/using-k6/k6-options/reference/#console-output
  if (!ok) {
    const headers = res.headers || {};
    const trace = headers['Traceresponse'] || headers['Traceparent'] || headers['X-Trace-Id'] || headers['Trace-Id'] || '';
    const body = (res.body && String(res.body).slice(0, 512)) || '';
    console.error(`order created failed: status=${res.status} duration_ms=${res.timings.duration.toFixed(2)} trace=${trace} body=${body}`);
    return;
  }
  if (res.timings.duration >= 400) {
    const headers = res.headers || {};
    const trace = headers['Traceresponse'] || headers['Traceparent'] || headers['X-Trace-Id'] || headers['Trace-Id'] || '';
    console.warn(`slow place: status=${res.status} duration_ms=${res.timings.duration.toFixed(2)} trace=${trace}`);
  }
  const body = res.json();
  if (body.pricing_degraded) degraded.add(1);
  const get = http.get(`${BASE}/v1/orders/${body.order_id}`, { tags: { name: 'GET /v1/orders/{id}' } });
  const got = check(get, { 'order readable': (r) => r.status === 200 });
  if (!got) {
    const headers = get.headers || {};
    const trace = headers['Traceresponse'] || headers['Traceparent'] || headers['X-Trace-Id'] || headers['Trace-Id'] || '';
    const gbody = (get.body && String(get.body).slice(0, 512)) || '';
    console.error(`order readable failed: status=${get.status} duration_ms=${get.timings.duration.toFixed(2)} trace=${trace} body=${gbody}`);
  }
}
