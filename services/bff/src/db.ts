/**
 * PostgreSQL 访问（node-postgres）：https://node-postgres.com/apis/pool
 *
 * 只读平台拥有的数据：catalog（商品目录、类目、演示客户列表）与 ops 状态视图（taskStatus）。
 * 订单与库存不再直接查库：订单走 order 的 gRPC（ListCustomerOrders / GetOrderTimeline / GetOrder），
 * 可售量走 inventory 的 GetAvailability（src/availability.ts）。原来的 withCustomer()（SET app.customer_id + RLS）已删除，
 * 对应的 RLS 策略与授权在 services/order/migrations/0028 收回。
 */
import pg from 'pg';
import { config } from './config.js';
import { log } from './log.js';

export const pool = new pg.Pool({
  connectionString: config.databaseUrl,
  max: config.pgPoolMax,
  idleTimeoutMillis: 30_000,
  connectionTimeoutMillis: 2_000,
  statement_timeout: 2_000, // 服务端语句超时，防止慢查询拖垮 BFF
  application_name: 'bff',
});

// 空闲连接被服务端断开（主库切换、HAProxy on-marked-down shutdown-sessions、数据库重启）时，pg.Pool 会在池对象上
// 触发 'error' 事件；没有监听器时 Node 把它当作未处理异常，整个 BFF 进程崩溃（2026-11-26 Patroni 切换演练实测：
// "Unhandled 'error' event … Connection terminated unexpectedly"）。池已自动丢弃该连接，下一次查询会新建连接
// 连到新主库，所以这里只记录日志即可。https://node-postgres.com/apis/pool#error
pool.on('error', (err) => {
  log.warn('idle postgres connection closed by server; pool will reconnect', { err: err.message });
});

export async function query<T extends pg.QueryResultRow>(sql: string, params: unknown[] = []): Promise<T[]> {
  return (await pool.query<T>(sql, params)).rows;
}
