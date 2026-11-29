/**
 * BFF 配置：全部来自环境变量（12-Factor：https://12factor.net/config）。
 */
const env = (k: string, d: string): string => process.env[k] ?? d;
const num = (k: string, d: number): number => Number(process.env[k] ?? d);
/** 必填的密钥类变量：没有默认值，缺失时启动即失败（fail fast），避免用公开的开发密钥运行 */
const required = (k: string): string => {
  const v = process.env[k];
  if (v === undefined || v === '') throw new Error(`environment variable ${k} is required (see scripts/gen-secrets.py)`);
  return v;
};

export const config = {
  port: num('PORT', 4000),
  /** bff_reader：只读角色，只能读平台拥有的 catalog（商品目录）与 ops 状态视图；订单 / 库存一律经 gRPC（见 docs/architecture.md） */
  databaseUrl: env('DATABASE_URL', 'postgresql://bff_reader@postgres:5432/simple?application_name=bff'),
  pgPoolMax: num('PG_POOL_MAX', 10),
  /** gRPC 目标：grpc-js 支持 dns:/// 解析，https://github.com/grpc/grpc/blob/master/doc/naming.md */
  orderAddr: env('ORDER_ADDR', 'dns:///order:9090'),
  recommendationAddr: env('RECOMMENDATION_ADDR', 'dns:///recommendation:8004'),
  inventoryAddr: env('INVENTORY_ADDR', 'dns:///inventory:9090'),
  orderTimeoutMs: num('ORDER_TIMEOUT_MS', 3000),
  /** 可售量查询超时：超时即按 0 降级（见 src/availability.ts），不能拖慢商品列表 */
  inventoryTimeoutMs: num('INVENTORY_TIMEOUT_MS', 300),
  recommendationTimeoutMs: num('RECOMMENDATION_TIMEOUT_MS', 200),
  protoDir: env('PROTO_DIR', new URL('../../../proto', import.meta.url).pathname),
  /** 演示用“模拟支付”：BFF 代替支付渠道对 payment-adapter 发起带 HMAC 签名的回调。生产必须关闭。 */
  paymentSimulator: env('PAYMENT_SIMULATOR', 'false') === 'true',
  paymentAdapterUrl: env('PAYMENT_ADAPTER_URL', 'http://payment-adapter:8080'),
  /** 仅模拟支付时需要；密钥由 scripts/gen-secrets.py 生成，经环境变量注入 */
  paymentHmacSecret: env('PAYMENT_SIMULATOR', 'false') === 'true' ? required('PAYMENT_HMAC_SECRET') : '',
  /** Redis Cluster 种子节点（逗号分隔）；为空则不启用商品读缓存。见 src/cache.ts */
  redisAddrs: env('REDIS_ADDRS', ''),
  redisPassword: env('REDIS_PASSWORD', ''),
  /** 商品读缓存 TTL（秒）；0 表示关闭 */
  cacheTtlSeconds: num('CACHE_TTL_SECONDS', 5),
  /** 收到 SIGTERM 后先把 /readyz 置为失败，等待负载均衡摘流量，再关闭监听 */
  shutdownDrainMs: num('SHUTDOWN_DRAIN_MS', 3000),
} as const;
