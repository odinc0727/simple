/**
 * AvailabilityBatcher 单元测试：同一轮合并为一次调用、去重、超过 200 个分片、inventory 故障降级为 0。
 *   node:test https://nodejs.org/api/test.html
 */
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { AvailabilityBatcher, MAX_IDS_PER_CALL } from '../src/availability.ts';

const fake = (calls: string[][], fail = false) => async (ids: string[]) => {
  calls.push(ids);
  if (fail) throw Object.assign(new Error('unavailable'), { code: 14 });
  return new Map(ids.map((id) => [id, id.length * 10]));
};

test('concurrent loads in one tick become one deduplicated call', async () => {
  const calls: string[][] = [];
  const b = new AvailabilityBatcher(fake(calls), () => assert.fail('must not degrade'));
  const [a, list, again] = await Promise.all([b.load('a'), b.loadMany(['bb', 'ccc', 'a']), b.load('bb')]);
  assert.equal(a, 10);
  assert.deepEqual(list, [20, 30, 10]);
  assert.equal(again, 20);
  assert.equal(calls.length, 1);
  assert.deepEqual(calls[0], ['a', 'bb', 'ccc']);
});

test('separate ticks are separate calls (no caching)', async () => {
  const calls: string[][] = [];
  const b = new AvailabilityBatcher(fake(calls), () => undefined);
  await b.load('a');
  await b.load('a');
  assert.equal(calls.length, 2);
});

test('more than MAX_IDS_PER_CALL ids are split into chunks', async () => {
  const calls: string[][] = [];
  const b = new AvailabilityBatcher(fake(calls), () => undefined);
  const ids = Array.from({ length: MAX_IDS_PER_CALL + 5 }, (_, i) => `p${i}`);
  const got = await b.loadMany(ids);
  assert.equal(got.length, ids.length);
  assert.deepEqual(calls.map((c) => c.length), [MAX_IDS_PER_CALL, 5]);
});

test('inventory failure degrades the whole batch to 0 and reports once', async () => {
  const calls: string[][] = [];
  let degraded = 0;
  const b = new AvailabilityBatcher(fake(calls, true), () => degraded++);
  assert.deepEqual(await b.loadMany(['a', 'b']), [0, 0]);
  assert.equal(degraded, 1);
});

test('ids missing from the response count as 0', async () => {
  const b = new AvailabilityBatcher(async () => new Map([['a', 5]]), () => undefined);
  assert.deepEqual(await b.loadMany(['a', 'zzz']), [5, 0]);
});
