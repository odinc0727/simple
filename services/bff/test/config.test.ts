/**
 * BFF 配置的单元测试（Node 内置测试运行器 + 原生 TypeScript 类型擦除，无额外依赖）。
 *   npm test   （= node --test test/）
 *   node:test：https://nodejs.org/api/test.html
 *   类型擦除：  https://nodejs.org/api/typescript.html#type-stripping
 * config.ts 在模块求值时读取环境变量，所以每个用例先设好 env，再用带唯一查询串的 URL 重新导入一份新模块。
 */
import { test } from 'node:test';
import assert from 'node:assert/strict';

let n = 0;
const loadConfig = async (env: Record<string, string | undefined>) => {
  const saved = { ...process.env };
  for (const [k, v] of Object.entries(env)) {
    if (v === undefined) delete process.env[k];
    else process.env[k] = v;
  }
  try {
    return (await import(`../src/config.ts?case=${++n}`)).config;
  } finally {
    process.env = saved;
  }
};

test('payment simulator requires PAYMENT_HMAC_SECRET (fail fast, no public default)', async () => {
  await assert.rejects(
    loadConfig({ PAYMENT_SIMULATOR: 'true', PAYMENT_HMAC_SECRET: undefined }),
    /PAYMENT_HMAC_SECRET is required/,
  );
  await assert.rejects(loadConfig({ PAYMENT_SIMULATOR: 'true', PAYMENT_HMAC_SECRET: '' }), /is required/);
});

test('secret is read from the environment when the simulator is on', async () => {
  const c = await loadConfig({ PAYMENT_SIMULATOR: 'true', PAYMENT_HMAC_SECRET: 'abc123' });
  assert.equal(c.paymentSimulator, true);
  assert.equal(c.paymentHmacSecret, 'abc123');
});

test('simulator off: no secret needed and none is configured', async () => {
  const c = await loadConfig({ PAYMENT_SIMULATOR: undefined, PAYMENT_HMAC_SECRET: undefined });
  assert.equal(c.paymentSimulator, false);
  assert.equal(c.paymentHmacSecret, '');
});

test('default DATABASE_URL carries no password', async () => {
  const c = await loadConfig({ DATABASE_URL: undefined });
  assert.equal(new URL(c.databaseUrl).password, '');
  assert.equal(new URL(c.databaseUrl).username, 'bff_reader');
});
