/**
 * 单页演示：
 *   ① 选择客户（x-customer-id）  ② 浏览商品（库存 / 相似推荐）并加入购物车
 *   ③ 下单（幂等键在客户端生成，重试安全） ④ 订单详情（轮询状态、状态时间线、模拟支付）
 *   ⑤ 我的订单  ⑥ 异步任务状态（outbox / inbox / 定时任务）
 * Apollo React hooks：https://www.apollographql.com/docs/react/data/queries
 */
import { useEffect, useMemo, useState } from 'react';
import { useMutation, useQuery } from '@apollo/client/react';
import { CombinedGraphQLErrors } from '@apollo/client/errors';
import { getCustomerId, setCustomerId } from './apollo';
import { CUSTOMERS, MY_ORDERS, ORDER, PLACE_ORDER, PRODUCTS, SIMULATE_PAYMENT, TASK_STATUS } from './queries';

interface Customer { id: string; name: string; tier: string }
interface Similar { id: string; sku: string; name: string; distance: number }
interface Product { id: string; sku: string; name: string; category: string; priceCents: number; available: number; similar: Similar[] }
interface Order {
  id: string; status: string; subtotalCents: number; discountCents: number; totalCents: number;
  pricingDegraded: boolean; createdAt: string;
  items: { productId: string; quantity: number; unitPriceCents: number; product: { sku: string; name: string } | null }[];
  timeline: { fromStatus: string | null; toStatus: string; changedAt: string; changedBy: string }[];
}
interface OrderSummary { id: string; status: string; totalCents: number; itemCount: number; createdAt: string }
interface TaskStatus {
  outbox: { source: string; status: string; messages: number; maxAttempts: number | null; oldestAgeSeconds: number | null; estimated: boolean }[];
  inbox: { consumer: string; eventType: string; total: number; last5m: number; lastReceivedAt: string | null; estimated: boolean }[];
  jobs: { jobName: string; status: string; finishedAt: string | null; affected: number | null; detail: string | null }[];
}

const yuan = (cents: number) => `¥${(cents / 100).toFixed(2)}`;
const FINAL = new Set(['paid', 'cancelled', 'completed']);
const CITIES = { 上海: [121.47, 31.23], 北京: [116.4, 39.9], 深圳: [114.06, 22.54], 杭州: [120.16, 30.27] } as const;

/** 从 Apollo 错误中取出 BFF 设置的 extensions.code */
function errorText(e: unknown): string {
  if (CombinedGraphQLErrors.is(e)) {
    const g = e.errors[0];
    return `${String(g?.extensions?.code ?? 'ERROR')}: ${g?.message ?? ''}`;
  }
  return e instanceof Error ? e.message : String(e);
}

export function App() {
  const [customer, setCustomer] = useState(getCustomerId());
  const [orderId, setOrderId] = useState<string | null>(null);
  const customers = useQuery<{ customers: Customer[] }>(CUSTOMERS);

  useEffect(() => {
    const first = customers.data?.customers[0]?.id;
    if (!customer && first) { setCustomerId(first); setCustomer(first); }
  }, [customer, customers.data]);

  return (
    <main>
      <header>
        <h1>simple · 订单演示</h1>
        <label>
          当前客户：
          <select data-testid="customer" value={customer}
            onChange={(e) => { setCustomerId(e.target.value); setCustomer(e.target.value); setOrderId(null); }}>
            {customers.data?.customers.map((c) => (
              <option key={c.id} value={c.id}>{c.name}（{c.tier}）</option>
            ))}
          </select>
        </label>
      </header>
      {customer && (
        <div className="grid">
          <Shop key={customer} onPlaced={setOrderId} />
          <section>
            {orderId && <OrderDetail id={orderId} />}
            <MyOrders key={customer} onPick={setOrderId} />
          </section>
          <Tasks />
        </div>
      )}
    </main>
  );
}

function Shop({ onPlaced }: { onPlaced: (id: string) => void }) {
  const [category, setCategory] = useState('');
  const [q, setQ] = useState('');
  const search = q.trim().length > 0;
  const { data, loading, error } = useQuery<{ categories: { code: string; name: string }[]; products?: Product[]; searchProducts?: Product[] }>(
    PRODUCTS, { variables: { category: category || null, q: q.trim(), search } });
  const [cart, setCart] = useState<Record<string, number>>({});
  const [city, setCity] = useState<keyof typeof CITIES>('上海');
  const [msg, setMsg] = useState<string | null>(null);
  const [placeOrder, { loading: placing }] = useMutation<{ placeOrder: { id: string } }>(PLACE_ORDER, {
    refetchQueries: [PRODUCTS, MY_ORDERS],
  });
  const products = (search ? data?.searchProducts : data?.products) ?? [];
  const total = useMemo(
    () => products.reduce((s, p) => s + (cart[p.id] ?? 0) * p.priceCents, 0), [products, cart]);

  async function submit() {
    setMsg(null);
    const [lon, lat] = CITIES[city];
    try {
      const res = await placeOrder({
        variables: {
          input: {
            items: Object.entries(cart).filter(([, q]) => q > 0).map(([productId, quantity]) => ({ productId, quantity })),
            shipToLon: lon, shipToLat: lat,
            idempotencyKey: crypto.randomUUID(), // 同一次提交的重试复用同一个键
          },
        },
      });
      if (res.data) { onPlaced(res.data.placeOrder.id); setCart({}); }
    } catch (e) {
      setMsg(errorText(e));
    }
  }

  if (error) return <section className="error">{errorText(error)}</section>;
  return (
    <section>
      <h2>商品</h2>
      <div className="row">
        <label>类目：
          <select value={category} onChange={(e) => setCategory(e.target.value)} data-testid="category">
            <option value="">全部</option>
            {(data?.categories ?? []).map((c) => <option key={c.code} value={c.code}>{c.name}</option>)}
          </select>
        </label>
        <label>搜索：<input value={q} onChange={(e) => setQ(e.target.value)} placeholder="商品名，如 蓝牙耳机" data-testid="search" /></label>
        {loading && <span className="muted">加载商品…</span>}
      </div>
      <table data-testid="products">
        <thead><tr><th>SKU</th><th>名称</th><th>价格</th><th>可用库存</th><th>相似推荐</th><th>数量</th></tr></thead>
        <tbody>
          {products.map((p) => (
            <tr key={p.id}>
              <td>{p.sku}</td><td>{p.name}</td><td>{yuan(p.priceCents)}</td><td>{p.available}</td>
              <td className="muted">{p.similar.map((s) => s.name).join('、') || '—'}</td>
              <td>
                <input type="number" min={0} max={99} value={cart[p.id] ?? 0} data-testid={`qty-${p.sku}`}
                  onChange={(e) => setCart({ ...cart, [p.id]: Math.max(0, Number(e.target.value)) })} />
              </td>
            </tr>
          ))}
        </tbody>
      </table>
      <div className="row">
        <label>收货城市：
          <select value={city} onChange={(e) => setCity(e.target.value as keyof typeof CITIES)}>
            {Object.keys(CITIES).map((c) => <option key={c}>{c}</option>)}
          </select>
        </label>
        <span>原价合计 {yuan(total)}</span>
        <button data-testid="place-order" disabled={placing || total === 0} onClick={submit}>
          {placing ? '下单中…' : '下单'}
        </button>
      </div>
      {msg && <p className="error" data-testid="order-error">{msg}</p>}
    </section>
  );
}

function OrderDetail({ id }: { id: string }) {
  const [poll, setPoll] = useState(1000);
  const { data, error } = useQuery<{ order: Order | null }>(ORDER, { variables: { id }, pollInterval: poll });
  const [pay, { loading }] = useMutation(SIMULATE_PAYMENT);
  const o = data?.order;
  // 终态后停止轮询（paid / cancelled）
  useEffect(() => { if (o && FINAL.has(o.status)) setPoll(0); else setPoll(1000); }, [o?.status]);

  if (error) return <div className="card error">{errorText(error)}</div>;
  if (!o) return <div className="card">加载订单…</div>;
  return (
    <div className="card" data-testid="order-detail">
      <h2>订单 <code>{o.id.slice(0, 13)}…</code></h2>
      <p>
        状态：<b data-testid="order-status" className={`st-${o.status}`}>{o.status}</b>
        {o.pricingDegraded && <span className="warn">（计价降级：按原价）</span>}
      </p>
      <p>小计 {yuan(o.subtotalCents)} − 优惠 {yuan(o.discountCents)} = <b data-testid="order-total">{yuan(o.totalCents)}</b></p>
      <ul>{o.items.map((i) => <li key={i.productId}>{i.product?.name ?? i.productId} × {i.quantity} @ {yuan(i.unitPriceCents)}</li>)}</ul>
      {o.status === 'created' && (
        <div className="row">
          <button data-testid="pay-ok" disabled={loading} onClick={() => pay({ variables: { orderId: id, succeed: true } })}>模拟支付成功</button>
          <button data-testid="pay-fail" disabled={loading} onClick={() => pay({ variables: { orderId: id, succeed: false } })}>模拟支付失败</button>
        </div>
      )}
      <h3>状态时间线</h3>
      <ol data-testid="timeline">
        {o.timeline.map((t) => (
          <li key={t.changedAt + t.toStatus}>{new Date(t.changedAt).toLocaleTimeString()} {t.fromStatus ?? '∅'} → {t.toStatus} <span className="muted">by {t.changedBy}</span></li>
        ))}
      </ol>
    </div>
  );
}

function MyOrders({ onPick }: { onPick: (id: string) => void }) {
  const { data } = useQuery<{ myOrders: OrderSummary[] }>(MY_ORDERS, { pollInterval: 3000 });
  return (
    <div className="card">
      <h2>我的订单</h2>
      <ul data-testid="my-orders">
        {data?.myOrders.map((o) => (
          <li key={o.id}><a href="#" onClick={(e) => { e.preventDefault(); onPick(o.id); }}>{o.id.slice(0, 13)}…</a>
            {' '}{o.status} · {o.itemCount} 件 · {yuan(o.totalCents)}</li>
        ))}
      </ul>
    </div>
  );
}

function Tasks() {
  const { data } = useQuery<{ taskStatus: TaskStatus }>(TASK_STATUS, { pollInterval: 3000 });
  const t = data?.taskStatus;
  return (
    <section data-testid="tasks">
      <h2>异步任务状态</h2>
      <h3>Outbox</h3>
      <table><tbody>{t?.outbox.map((r) => (
        <tr key={r.source + r.status}><td>{r.source}</td><td>{r.status}</td><td>{r.estimated ? `≈${r.messages}` : r.messages}</td>
          <td className="muted">{r.maxAttempts != null && `最大重试 ${r.maxAttempts}`}{r.status === 'pending' && r.oldestAgeSeconds != null && `，积压最老 ${r.oldestAgeSeconds}s`}</td></tr>
      ))}</tbody></table>
      <h3>Inbox（消费去重）</h3>
      <table><tbody>{t?.inbox.map((r) => (
        <tr key={r.consumer + r.eventType}><td>{r.consumer}</td><td>{r.eventType}</td><td>{r.estimated ? `≈${r.total}` : r.total}</td><td className="muted">5 分钟内 {r.last5m}</td></tr>
      ))}</tbody></table>
      <h3>定时任务</h3>
      <table><tbody>{t?.jobs.map((r) => (
        <tr key={r.jobName}><td>{r.jobName}</td><td>{r.status}</td><td className="muted">{r.finishedAt && new Date(r.finishedAt).toLocaleString()} {r.detail}</td></tr>
      ))}</tbody></table>
    </section>
  );
}
