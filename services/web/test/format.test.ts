import { test } from 'node:test';
import assert from 'node:assert/strict';
import { isFinalStatus, yuan } from '../src/format.ts';

test('yuan formats integer cents with two decimals', () => {
  assert.equal(yuan(0), '¥0.00');
  assert.equal(yuan(5), '¥0.05');
  assert.equal(yuan(39900), '¥399.00');
  assert.equal(yuan(123456), '¥1234.56');
});

test('isFinalStatus stops polling only on terminal states', () => {
  for (const s of ['paid', 'cancelled', 'completed']) assert.equal(isFinalStatus(s), true, s);
  for (const s of ['created', 'shipped', '']) assert.equal(isFinalStatus(s), false, s);
});
