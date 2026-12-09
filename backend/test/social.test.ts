import assert from 'node:assert/strict';
import { test } from 'node:test';
import { isReactionType, keys } from '../src/core/social.js';

test('las llaves sociales conservan el prefijo y orden esperado', () => {
  assert.equal(keys.note('n-1'), 'note#n-1');
  assert.equal(keys.comment('2026-11-30T12:00:00.000Z', 'c-1'), 'comment#2026-11-30T12:00:00.000Z#c-1');
  assert.equal(keys.reaction('like', 'u-1'), 'reaction#like#u-1');
  assert.equal(keys.delivery('d-1'), 'delivery#d-1');
});

test('solo se aceptan los cinco tipos de reacción conocidos', () => {
  assert.equal(isReactionType('like'), true);
  assert.equal(isReactionType('party'), true);
  assert.equal(isReactionType('thumbsup'), false);
});
