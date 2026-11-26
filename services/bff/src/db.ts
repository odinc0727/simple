/**
 * PostgreSQL 访问（node-postgres）：https://node-postgres.com/apis/pool
 *
 * 所有“客户可见”的查询都走 withCustomer()：
 *   BEGIN READ ONLY → set_config('app.customer_id', $1, true) → 查询 → COMMIT
 * is_local = true 使设置只在本事务内有效，连接归还连接池后不会泄漏给下一个请求；
 * orders 表的 RLS 策略据此只放行该客户的订单。
 *   https://www.postgresql.org/docs/current/functions-admin.html#FUNCTIONS-ADMIN-SET
 *   https://www.postgresql.org/docs/current/ddl-rowsecurity.html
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

export async function withCustomer<T>(customerId: string, fn: (c: pg.PoolClient) => Promise<T>): Promise<T> {
  const client = await pool.connect();
  try {
    await client.query('BEGIN READ ONLY');
    await client.query("SELECT set_config('app.customer_id', $1, true)", [customerId]);
    const out = await fn(client);
    await client.query('COMMIT');
    return out;
  } catch (e) {
    await client.query('ROLLBACK').catch(() => undefined);
    throw e;
  } finally {
    client.release();
  }
}
