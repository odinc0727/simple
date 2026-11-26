import { test } from 'node:test';
import assert from 'node:assert/strict';
import { likeEscape } from '../src/sql.ts';

test('likeEscape escapes LIKE wildcards and the escape character', () => {
  assert.equal(likeEscape('蓝牙耳机'), '蓝牙耳机');
  assert.equal(likeEscape('100%'), '100\\%');
  assert.equal(likeEscape('a_b'), 'a\\_b');
  assert.equal(likeEscape('c:\\x'), 'c:\\\\x');
});
