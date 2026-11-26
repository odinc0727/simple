/**
 * BFF 入口：graphql-yoga 运行在 Node.js 原生 http 服务器上。
 *   https://the-guild.dev/graphql/yoga-server/docs （快速开始即为 node:http 集成）
 *
 * 端点：
 *   POST/GET /graphql  GraphQL（GET 时浏览器打开 GraphiQL）
 *   GET /healthz       存活探针（进程在即可）
 *   GET /readyz        就绪探针（PostgreSQL 可用且未在停机中）
 *   GET /metrics       Prometheus 指标（Yoga 插件 + prom-client 默认进程指标 + 业务降级计数）
 *     https://the-guild.dev/graphql/yoga-server/docs/features/monitoring#prometheus
 * 优雅停机：SIGTERM → readyz 返回 503 → 等待 SHUTDOWN_DRAIN_MS → 停止接收新连接、等待在途请求 → 关闭连接池 / gRPC 通道
 */
import { createServer } from 'node:http';
import { createYoga, createSchema } from 'graphql-yoga';
import { usePrometheus } from '@graphql-yoga/plugin-prometheus';
import { collectDefaultMetrics, register } from '@prometheus-io/client';
import { config } from './config.js';
import { pool } from './db.js';
import { closeAll } from './grpc.js';
import { log } from './log.js';
import { redis, resolvers, type Ctx } from './resolvers.js';
import { typeDefs } from './schema.js';

collectDefaultMetrics(); // 事件循环延迟、堆内存、GC 等：https://github.com/siimon/prom-client#default-metrics

let shuttingDown = false;

const yoga = createYoga<object, Ctx>({
  schema: createSchema({ typeDefs, resolvers }),
  graphqlEndpoint: '/graphql',
  landingPage: false,
  context: ({ request }) => ({ customerId: request.headers.get('x-customer-id') }),
  plugins: [
    usePrometheus({
      endpoint: '/metrics',
      registry: register,
      metrics: {
        graphql_envelop_request_duration: true,
        graphql_envelop_phase_execute: true,
        graphql_envelop_error_result: true,
        graphql_yoga_http_duration: true,
      },
    }),
  ],
});

const server = createServer(async (req, res) => {
  if (req.url === '/healthz') {
    res.writeHead(200, { 'content-type': 'text/plain' }).end('ok');
    return;
  }
  if (req.url === '/readyz') {
    let ok = !shuttingDown;
    if (ok) ok = await pool.query('SELECT 1').then(() => true, () => false);
    res.writeHead(ok ? 200 : 503, { 'content-type': 'application/json' })
      .end(JSON.stringify({ postgres: ok ? 'ok' : 'down', shutdown: shuttingDown }));
    return;
  }
  return yoga(req, res);
});
// 防止慢客户端占用连接：https://nodejs.org/api/http.html#serverrequesttimeout
server.requestTimeout = 10_000;
server.headersTimeout = 5_000;
server.keepAliveTimeout = 65_000; // 大于常见 LB 空闲超时（如 60s），避免 502

server.listen(config.port, () => log.info('http listening', { addr: `:${config.port}`, graphql: '/graphql' }));

async function shutdown(sig: string): Promise<void> {
  if (shuttingDown) return;
  shuttingDown = true;
  log.info('shutdown requested', { signal: sig, drain_ms: config.shutdownDrainMs });
  await new Promise((r) => setTimeout(r, config.shutdownDrainMs));
  await new Promise<void>((r) => server.close(() => r()));
  server.closeIdleConnections();
  closeAll();
  redis?.disconnect();
  await pool.end();
  log.info('shutdown complete');
  process.exit(0);
}
process.on('SIGTERM', () => void shutdown('SIGTERM'));
process.on('SIGINT', () => void shutdown('SIGINT'));
