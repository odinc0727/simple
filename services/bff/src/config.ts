/**
 * BFF 配置：全部来自环境变量（12-Factor：https://12factor.net/config）。
 */
const env = (k: string, d: string): string => process.env[k] ?? d;
const num = (k: string, d: number): number => Number(process.env[k] ?? d);

export const config = {
  port: num('PORT', 4000),
  /** bff_reader：只读角色，订单数据受 RLS 约束（见 db/migrations/0005、0013） */
  databaseUrl: env('DATABASE_URL', 'postgresql://bff_reader:bff_reader@postgres:5432/simple?application_name=bff'),
  pgPoolMax: num('PG_POOL_MAX', 10),
  /** gRPC 目标：grpc-js 支持 dns:/// 解析，https://github.com/grpc/grpc/blob/master/doc/naming.md */
  orderAddr: env('ORDER_ADDR', 'dns:///order:9090'),
  recommendationAddr: env('RECOMMENDATION_ADDR', 'dns:///recommendation:8004'),
  orderTimeoutMs: num('ORDER_TIMEOUT_MS', 3000),
  recommendationTimeoutMs: num('RECOMMENDATION_TIMEOUT_MS', 200),
  protoDir: env('PROTO_DIR', new URL('../../../proto', import.meta.url).pathname),
  /** 演示用“模拟支付”：BFF 代替支付渠道对 payment-adapter 发起带 HMAC 签名的回调。生产必须关闭。 */
  paymentSimulator: env('PAYMENT_SIMULATOR', 'false') === 'true',
  paymentAdapterUrl: env('PAYMENT_ADAPTER_URL', 'http://payment-adapter:8080'),
  paymentHmacSecret: env('PAYMENT_HMAC_SECRET', 'dev-only-secret'),
  /** 收到 SIGTERM 后先把 /readyz 置为失败，等待负载均衡摘流量，再关闭监听 */
  shutdownDrainMs: num('SHUTDOWN_DRAIN_MS', 3000),
} as const;
