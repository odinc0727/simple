/**
 * gRPC 客户端（@grpc/grpc-js + @grpc/proto-loader 动态加载 .proto）
 *   https://grpc.io/docs/languages/node/basics/
 *   https://github.com/grpc/grpc-node/tree/master/packages/proto-loader
 *
 * 可用性设计：
 *   - 每次调用都带 deadline（超时），避免请求无限挂起：https://grpc.io/docs/guides/deadlines/
 *   - 通过 service config 开启客户端重试（仅 UNAVAILABLE，指数退避）：https://grpc.io/docs/guides/retry/
 *     PlaceOrder 也可重试：请求携带 idempotency_key，订单服务保证同键只建一单。
 *   - keepalive 探测半开连接：https://grpc.io/docs/guides/keepalive/
 * inventory 只用 GetAvailability（商品可售量，见 src/availability.ts）；只读，UNAVAILABLE 重试安全。
 * recommendation 是 C++ bRPC 服务，同端口支持 gRPC(h2)，grpc-js 可直接调用。
 */
import * as grpc from '@grpc/grpc-js';
import * as protoLoader from '@grpc/proto-loader';
import { config } from './config.js';

const loaderOpts: protoLoader.Options = { keepCase: false, longs: String, enums: String, defaults: true, oneofs: true };

const serviceConfig = (service: string) =>
  JSON.stringify({
    methodConfig: [
      {
        name: [{ service }],
        retryPolicy: {
          maxAttempts: 3,
          initialBackoff: '0.05s',
          maxBackoff: '0.5s',
          backoffMultiplier: 2,
          retryableStatusCodes: ['UNAVAILABLE'],
        },
      },
    ],
  });

const channelOpts = (service: string): grpc.ChannelOptions => ({
  'grpc.service_config': serviceConfig(service),
  'grpc.enable_retries': 1,
  'grpc.keepalive_time_ms': 30_000,
  'grpc.keepalive_timeout_ms': 5_000,
});

function load(file: string, pkg: string[], svc: string): grpc.ServiceClientConstructor {
  const def = protoLoader.loadSync(`${config.protoDir}/${file}`, { ...loaderOpts, includeDirs: [config.protoDir] });
  let node: unknown = grpc.loadPackageDefinition(def);
  for (const p of pkg) node = (node as Record<string, unknown>)[p];
  return (node as Record<string, grpc.ServiceClientConstructor>)[svc]!;
}

interface OrderItemMsg { productId: string; quantity: number; unitPriceCents: string }
export interface OrderMsg {
  orderId: string; customerId: string; status: string;
  subtotalCents: string; discountCents: string; totalCents: string;
  items: OrderItemMsg[]; pricingDegraded: boolean; createdAt: string;
}
export interface SimilarMsg { productId: string; sku: string; name: string; distance: number }
export interface OrderSummaryMsg { orderId: string; status: string; totalCents: string; itemCount: number; createdAt: string }
export interface StatusChangeMsg { fromStatus: string; toStatus: string; changedAt: string; changedBy: string }
export interface AvailabilityMsg { productId: string; available: string }

const OrderService = load('simple/order/v1/order.proto', ['simple', 'order', 'v1'], 'OrderService');
const InventoryService = load('simple/inventory/v1/inventory.proto', ['simple', 'inventory', 'v1'], 'InventoryService');
const RecommendationService = load(
  'simple/recommendation/v1/recommendation.proto', ['simple', 'recommendation', 'v1'], 'RecommendationService');

export const orderClient = new OrderService(config.orderAddr, grpc.credentials.createInsecure(),
  channelOpts('simple.order.v1.OrderService'));
export const inventoryClient = new InventoryService(config.inventoryAddr, grpc.credentials.createInsecure(),
  channelOpts('simple.inventory.v1.InventoryService'));
export const recommendationClient = new RecommendationService(config.recommendationAddr,
  grpc.credentials.createInsecure(), channelOpts('simple.recommendation.v1.RecommendationService'));

/** 把回调式一元调用包装成 Promise，并强制设置 deadline */
export function unary<Req, Res>(client: grpc.Client, method: string, req: Req, timeoutMs: number): Promise<Res> {
  return new Promise((resolve, reject) => {
    const fn = (client as unknown as Record<string, Function>)[method]!.bind(client);
    fn(req, new grpc.Metadata(), { deadline: Date.now() + timeoutMs },
      (err: grpc.ServiceError | null, res: Res) => (err ? reject(err) : resolve(res)));
  });
}

export function closeAll(): void {
  orderClient.close();
  inventoryClient.close();
  recommendationClient.close();
}

export { grpc };
