/**
 * ReadThroughCache 单元测试：命中 / 未命中回填 / Redis 故障降级到 loader / 熔断冷却。
 *   npm test   node:test https://nodejs.org/api/test.html
 */
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { ReadThroughCache, type KV } from '../src/cache.ts';

class MemKV implements KV {
  m = new Map<string, string>();
  fail = false;
  calls = 0;
  async get(k: string) { this.calls++; if (this.fail) throw new Error('ECONNREFUSED'); return this.m.get(k) ?? null; }
  async set(k: string, v: string) { this.calls++; if (this.fail) throw new Error('ECONNREFUSED'); this.m.set(k, v); return 'OK'; }
}
const tick = () => new Promise((r) => setImmediate(r));

test('miss → loader → backfill, then hit', async () => {
  const kv = new MemKV();
  const c = new ReadThroughCache(kv, 5);
  let loads = 0;
  const loader = async () => { loads++; return [{ id: 'a' }]; };
  assert.deepEqual(await c.get('k', loader), [{ id: 'a' }]);
  await tick();
  assert.deepEqual(await c.get('k', loader), [{ id: 'a' }]);
  assert.equal(loads, 1);
});

test('redis down: falls back to loader and opens breaker', async () => {
  const kv = new MemKV(); kv.fail = true;
  let t = 1000; let errors = 0;
  const c = new ReadThroughCache(kv, 5, 2000, () => { errors++; }, () => t);
  assert.equal(await c.get('k', async () => 42), 42);
  assert.equal(errors, 1);
  const calls = kv.calls;
  assert.equal(await c.get('k', async () => 43), 43);  // 冷却中：不访问 Redis
  assert.equal(kv.calls, calls);
  t += 2000; kv.fail = false;
  assert.equal(await c.get('k', async () => 44), 44);  // 冷却结束：恢复访问
  assert.ok(kv.calls > calls);
});

test('disabled cache (null client) always uses loader', async () => {
  const c = new ReadThroughCache(null, 5);
  assert.equal(await c.get('k', async () => 'db'), 'db');
});

test('loader errors propagate', async () => {
  const c = new ReadThroughCache(new MemKV(), 5);
  await assert.rejects(c.get('k', async () => { throw new Error('db down'); }), /db down/);
});
