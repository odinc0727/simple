/**
 * Resolver 实现。错误处理约定：
 *   - 业务错误抛 GraphQLError，并在 extensions.code 给出机器可读的错误码（前端据此展示）
 *     https://the-guild.dev/graphql/yoga-server/docs/features/error-masking
 *   - 非预期错误由 Yoga 的 error masking 统一隐藏细节（只记录日志），避免泄漏内部信息
 * 降级：推荐服务失败 → similar 返回 []，计数 bff_degraded_total{reason="recommendation_unavailable"}；
 *       库存服务失败 → available 按 0，计数 bff_degraded_total{reason="inventory_unavailable"}（src/availability.ts）
 * 数据来源（服务边界，见 docs/architecture.md）：
 *   catalog.* / ops 状态视图  → PostgreSQL（bff_reader，只读平台拥有的数据）
 *   订单、订单时间线、我的订单 → order gRPC；可售量 → inventory gRPC；相似商品 → recommendation gRPC
 */
import { createHmac, randomUUID } from 'node:crypto';
import { GraphQLError } from 'graphql';
import { Counter } from '@prometheus-io/client';
import { config } from './config.js';
import { query } from './db.js';
import { likeEscape } from './sql.js';
import {
  grpc, inventoryClient, orderClient, recommendationClient, unary,
  type AvailabilityMsg, type OrderMsg, type OrderSummaryMsg, type SimilarMsg, type StatusChangeMsg,
} from './grpc.js';
import { AvailabilityBatcher } from './availability.js';
import { log } from './log.js';
import { ReadThroughCache, createRedisCluster } from './cache.js';

/** 商品目录读缓存（Redis 故障时直接查库，见 cache.ts）。导出 redis 供 index.ts 关闭连接 */
export const redis = createRedisCluster(config.redisAddrs, config.redisPassword,
  (err) => log.warn('redis client error', { err: String(err) }));
const productCache = new ReadThroughCache(redis, config.cacheTtlSeconds, 2000,
  (op, err) => log.warn('redis cache unavailable, falling back to database', { op, err: String(err) }));

export interface Ctx {
  customerId: string | null;
}

const degraded = new Counter({
  name: 'bff_degraded_total',
  help: 'BFF 降级次数（按原因）',
  labelNames: ['reason'] as const,
});

/** 可售量：同一轮的请求合并成一次 inventory.GetAvailability；不缓存；失败降级为 0 */
const availability = new AvailabilityBatcher(
  async (productIds) => {
    const res = await unary<object, { items: AvailabilityMsg[] }>(inventoryClient, 'getAvailability',
      { productIds }, config.inventoryTimeoutMs);
    return new Map(res.items.map((i) => [i.productId, Number(i.available)]));
  },
  (err) => {
    degraded.inc({ reason: 'inventory_unavailable' });
    log.warn('inventory degraded: availability reported as 0', { err: (err as grpc.ServiceError).details ?? String(err) });
  },
);

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function requireCustomer(ctx: Ctx): string {
  if (!ctx.customerId || !UUID.test(ctx.customerId)) {
    throw new GraphQLError('missing or invalid x-customer-id header', { extensions: { code: 'UNAUTHENTICATED' } });
  }
  return ctx.customerId;
}

/** gRPC 状态码 → GraphQL 错误码（https://grpc.io/docs/guides/status-codes/） */
function fromGrpc(err: unknown): GraphQLError {
  const e = err as grpc.ServiceError;
  const map: Partial<Record<grpc.status, string>> = {
    [grpc.status.INVALID_ARGUMENT]: 'BAD_USER_INPUT',
    [grpc.status.NOT_FOUND]: 'NOT_FOUND',
    [grpc.status.FAILED_PRECONDITION]: 'INSUFFICIENT_STOCK',
    [grpc.status.PERMISSION_DENIED]: 'RISK_REJECTED',
    [grpc.status.RESOURCE_EXHAUSTED]: 'RATE_LIMITED',
    [grpc.status.UNAVAILABLE]: 'UNAVAILABLE',
    [grpc.status.DEADLINE_EXCEEDED]: 'TIMEOUT',
  };
  const code = map[e.code] ?? 'INTERNAL';
  if (code === 'INTERNAL') log.error('order rpc failed', { grpc_code: e.code, err: e.details });
  return new GraphQLError(code === 'INTERNAL' ? 'internal error' : e.details, { extensions: { code } });
}

interface ProductRow { id: string; sku: string; name: string; category: string; price_cents: string }
// 商品读路径的公共 SELECT（只读 catalog）。可售量不在 SQL 里：由 Product.available 字段解析器经 inventory gRPC 批量获取，
// 所以商品目录缓存里只有目录字段，可售量每次现取（拆分前用 ops.v_product_available 子查询，见 docs/db-performance.md B 项）。
// %s 是 WHERE 条件（列表 / 搜索 / 详情只看在售商品），%o 是排序 / 分页。
const PRODUCT_SELECT = `
  SELECT p.id, p.sku, p.name, p.category, p.price_cents
    FROM catalog.products p
   WHERE %s
   %o`;
const productSql = (where: string, tail: string) => PRODUCT_SELECT.replace('%s', where).replace('%o', tail);
const toProduct = (r: ProductRow) => ({
  id: r.id, sku: r.sku, name: r.name, category: r.category, priceCents: Number(r.price_cents),
});

/** 每页条数：默认 20，最多 50（不再一次返回全部商品：真实数据 2 万 SKU 时整表 + 逐个推荐要数秒，见 docs/db-performance.md） */
const pageSize = (n: number | undefined) => Math.min(Math.max(n ?? 20, 1), 50);

/** 类目编码 → 叶子编码列表（一级类目展开为全部子类目）；未知编码返回空数组 */
async function leafCategories(code: string): Promise<string[]> {
  return productCache.get(`bff:category-leaves:v1:${code}`, async () =>
    (await query<{ code: string }>(
      `SELECT code FROM catalog.categories WHERE code = $1 AND NOT EXISTS (SELECT 1 FROM catalog.categories c WHERE c.parent_code = $1)
       UNION ALL
       SELECT code FROM catalog.categories WHERE parent_code = $1`, [code])).map((r) => r.code));
}

async function loadOrder(ctx: Ctx, id: string) {
  const customerId = requireCustomer(ctx);
  if (!UUID.test(id)) throw new GraphQLError('invalid order id', { extensions: { code: 'BAD_USER_INPUT' } });
  let res: { order: OrderMsg };
  try {
    res = await unary(orderClient, 'getOrder', { orderId: id }, config.orderTimeoutMs);
  } catch (e) {
    if ((e as grpc.ServiceError).code === grpc.status.NOT_FOUND) return null;
    throw fromGrpc(e);
  }
  // 归属校验：订单服务的 GetOrder 是内部接口，不做客户隔离，由 BFF 保证只能看自己的订单
  if (res.order.customerId !== customerId) return null;
  return toOrder(res.order);
}

const toOrder = (o: OrderMsg) => ({
  id: o.orderId, customerId: o.customerId, status: o.status,
  subtotalCents: Number(o.subtotalCents), discountCents: Number(o.discountCents), totalCents: Number(o.totalCents),
  pricingDegraded: o.pricingDegraded, createdAt: o.createdAt,
  items: o.items.map((i) => ({ productId: i.productId, quantity: i.quantity, unitPriceCents: Number(i.unitPriceCents) })),
});

export const resolvers = {
  Query: {
    customers: async () =>
      query<{ id: string; name: string; tier: string }>(
        // 仅用于演示环境切换客户：只列出 0008 的种子客户（UUID 前缀 019abb00-0000-7000-8000-）。
        // 旧写法 id <= '019abb00-…-ffffffffffff' 把“比种子更早创建”的客户都算进来了：UUIDv7 按时间递增，
        // 真实数据集里 2026-11-25 之前注册的客户（14.9 万）全部满足，单次返回 6.9 MB。两端都限定后是主键范围扫描。
        `SELECT id, name, tier FROM catalog.customers
          WHERE id BETWEEN '019abb00-0000-7000-8000-000000000000' AND '019abb00-0000-7000-8000-ffffffffffff'
          ORDER BY id`),
    categories: async () => productCache.get('bff:categories:v1', async () => {
      const rows = await query<{ code: string; parent_code: string | null; name: string }>(
        'SELECT code, parent_code, name FROM catalog.categories ORDER BY sort, code');
      return rows.filter((r) => r.parent_code === null).map((t) => ({
        code: t.code, name: t.name,
        children: rows.filter((c) => c.parent_code === t.code).map((c) => ({ code: c.code, name: c.name, children: [] })),
      }));
    }),
    // 按 sku 键集分页（after = 上一页最后一个 sku）：OFFSET 翻到后面要先读完前面所有行，键集分页每页代价相同
    //   https://www.postgresql.org/docs/19/queries-limit.html
    products: async (_: unknown, a: { category?: string | null; after?: string | null; limit?: number }) => {
      const limit = pageSize(a.limit);
      const after = a.after ?? '';
      const key = `bff:products:v3:${a.category ?? '*'}:${after}:${limit}`;
      return productCache.get(key, async () => {
        if (a.category) {
          const leaves = await leafCategories(a.category);
          if (leaves.length === 0) return [];
          // 叶子类目用等值条件：能按 (category, sku) WHERE active 索引直接有序读出一页（0024）；
          // = ANY(数组) 时规划器不会拿它做有序扫描。一级类目展开成多个叶子，在售占比高，沿 sku 索引过滤即可。
          if (leaves.length === 1) {
            return (await query<ProductRow>(productSql('p.active AND p.category = $1 AND p.sku > $2', 'ORDER BY p.sku LIMIT $3'),
              [leaves[0], after, limit])).map(toProduct);
          }
          return (await query<ProductRow>(productSql('p.active AND p.category = ANY($1::text[]) AND p.sku > $2', 'ORDER BY p.sku LIMIT $3'),
            [leaves, after, limit])).map(toProduct);
        }
        return (await query<ProductRow>(productSql('p.active AND p.sku > $1', 'ORDER BY p.sku LIMIT $2'), [after, limit])).map(toProduct);
      });
    },
    // 商品名子串搜索（不缓存：长尾查询词命中率低）。
    // 2 个字符及以上：先用 catalog.name_bigrams 的 GIN 索引按“二元组包含”预筛，再用 ILIKE 精确复核（0024）。
    //   真实数据 307 个关键词实测平均 6.16 → 0.19 ms；中文常见 2 字词（手机、鼠标）pg_trgm 帮不上，见迁移注释。
    // 1 个字符：没有二元组（空数组被任何数组包含，加了反而让规划器误用索引），保持原来的 ILIKE。
    searchProducts: async (_: unknown, a: { query: string; after?: string | null; limit?: number }) => {
      const q = a.query.trim();
      const chars = [...q].length; // 按 Unicode 码点计数，与 PostgreSQL char_length 一致
      if (chars === 0 || chars > 50) {
        throw new GraphQLError('query must be 1..50 characters', { extensions: { code: 'BAD_USER_INPUT' } });
      }
      const where = chars >= 2
        ? `p.active AND catalog.name_bigrams(p.name) @> catalog.name_bigrams($4) AND p.name ILIKE '%' || $1 || '%' AND p.sku > $2`
        : `p.active AND p.name ILIKE '%' || $1 || '%' AND p.sku > $2`;
      const params: unknown[] = [likeEscape(q), a.after ?? '', pageSize(a.limit)];
      if (chars >= 2) params.push(q);
      return (await query<ProductRow>(productSql(where, 'ORDER BY p.sku LIMIT $3'), params)).map(toProduct);
    },
    product: async (_: unknown, { id }: { id: string }) => {
      if (!UUID.test(id)) return null;
      return productCache.get(`bff:product:v2:${id}`, async () => {
        const rows = await query<ProductRow>(productSql('p.active AND p.id = $1', ''), [id]);
        return rows[0] ? toProduct(rows[0]) : null;
      });
    },
    order: async (_: unknown, { id }: { id: string }, ctx: Ctx) => loadOrder(ctx, id),
    myOrders: async (_: unknown, { limit }: { limit: number }, ctx: Ctx) => {
      const customerId = requireCustomer(ctx);
      let res: { orders: OrderSummaryMsg[] };
      try {
        res = await unary(orderClient, 'listCustomerOrders',
          { customerId, limit: Math.min(Math.max(limit, 1), 50) }, config.orderTimeoutMs);
      } catch (e) {
        throw fromGrpc(e);
      }
      return res.orders.map((o) => ({
        id: o.orderId, status: o.status, totalCents: Number(o.totalCents), itemCount: o.itemCount, createdAt: o.createdAt,
      }));
    },
    taskStatus: async () => {
      const [outbox, inbox, jobs] = await Promise.all([
        query<Record<string, unknown>>('SELECT * FROM ops.v_outbox_status ORDER BY source, status'),
        query<Record<string, unknown>>('SELECT * FROM ops.v_inbox_status ORDER BY consumer, event_type'),
        query<Record<string, unknown>>('SELECT * FROM ops.v_job_latest ORDER BY job_name'),
      ]);
      const iso = (v: unknown) => (v instanceof Date ? v.toISOString() : null);
      const n = (v: unknown) => (v === null || v === undefined ? null : Number(v));
      return {
        outbox: outbox.map((r) => ({
          source: r.source, status: r.status, messages: n(r.messages), maxAttempts: n(r.max_attempts),
          oldestAgeSeconds: n(r.oldest_age_seconds), estimated: r.is_estimate === true,
        })),
        inbox: inbox.map((r) => ({
          consumer: r.consumer, eventType: r.event_type, total: n(r.total), last5m: n(r.last_5m),
          lastReceivedAt: iso(r.last_received_at), estimated: r.is_estimate === true,
        })),
        jobs: jobs.map((r) => ({
          jobName: r.job_name, status: r.status, startedAt: iso(r.started_at), finishedAt: iso(r.finished_at),
          affected: n(r.affected), detail: r.detail,
        })),
      };
    },
  },

  Product: {
    available: (p: { id: string }) => availability.load(p.id),
    similar: async (p: { id: string }, { limit }: { limit: number }) => {
      try {
        const res = await unary<object, { products: SimilarMsg[] }>(recommendationClient, 'similar',
          { productId: p.id, limit: Math.min(Math.max(limit, 1), 20) }, config.recommendationTimeoutMs);
        return res.products.map((s) => ({ id: s.productId, sku: s.sku, name: s.name, distance: s.distance }));
      } catch (e) {
        degraded.inc({ reason: 'recommendation_unavailable' });
        log.warn('recommendation degraded', { err: (e as grpc.ServiceError).details ?? String(e) });
        return [];
      }
    },
  },

  Order: {
    // 归属由 order 服务校验（请求带 customer_id，不属于该客户时返回空列表）
    timeline: async (o: { id: string; customerId: string }) => {
      let res: { changes: StatusChangeMsg[] };
      try {
        res = await unary(orderClient, 'getOrderTimeline', { orderId: o.id, customerId: o.customerId }, config.orderTimeoutMs);
      } catch (e) {
        throw fromGrpc(e);
      }
      return res.changes.map((c) => ({
        fromStatus: c.fromStatus === '' ? null : c.fromStatus, toStatus: c.toStatus, changedAt: c.changedAt, changedBy: c.changedBy,
      }));
    },
  },

  OrderItem: {
    product: async (i: { productId: string }) => {
      // 订单明细里的商品可能已下架（真实数据集约 5%），仍要显示名称，所以这里不加 p.active
      const rows = await query<ProductRow>(productSql('p.id = $1', ''), [i.productId]);
      return rows[0] ? toProduct(rows[0]) : null;
    },
  },

  Mutation: {
    placeOrder: async (
      _: unknown,
      { input }: { input: { items: { productId: string; quantity: number }[]; shipToLon: number; shipToLat: number; idempotencyKey?: string | null } },
      ctx: Ctx,
    ) => {
      const customerId = requireCustomer(ctx);
      try {
        const res = await unary<object, { order: OrderMsg }>(orderClient, 'placeOrder', {
          customerId,
          items: input.items,
          shipToLon: input.shipToLon,
          shipToLat: input.shipToLat,
          idempotencyKey: input.idempotencyKey || randomUUID(),
        }, config.orderTimeoutMs);
        return toOrder(res.order);
      } catch (e) {
        throw fromGrpc(e);
      }
    },

    simulatePayment: async (_: unknown, { orderId, succeed }: { orderId: string; succeed: boolean }, ctx: Ctx) => {
      if (!config.paymentSimulator) {
        throw new GraphQLError('payment simulator disabled', { extensions: { code: 'FORBIDDEN' } });
      }
      const order = await loadOrder(ctx, orderId);
      if (!order) throw new GraphQLError('order not found', { extensions: { code: 'NOT_FOUND' } });
      const body = JSON.stringify({
        order_id: order.id, amount_cents: order.totalCents, status: succeed ? 'succeeded' : 'failed',
        provider_txn_id: `sim-${order.id}`,
      });
      // 与 payment-adapter 相同的签名算法：hex(HMAC-SHA256(secret, body))
      const sig = createHmac('sha256', config.paymentHmacSecret).update(body).digest('hex');
      // fetch 由 undici 埋点自动注入 traceparent → payment-adapter 写入事件头 → 链路贯穿异步流程
      const resp = await fetch(`${config.paymentAdapterUrl}/v1/payments/callback`, {
        method: 'POST', headers: { 'content-type': 'application/json', 'x-signature': sig }, body,
        signal: AbortSignal.timeout(3000),
      });
      return { orderId: order.id, accepted: resp.ok, httpStatus: resp.status };
    },
  },
};
