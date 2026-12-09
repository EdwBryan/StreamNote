import assert from 'node:assert/strict';
import { test } from 'node:test';
import { MAX_PUSH_ATTEMPTS, retryablePushStatus } from '../src/core/push.js';

test('solo los errores transitorios de Web Push se reintentan desde SQS', () => {
  assert.equal(retryablePushStatus(undefined), true);
  assert.equal(retryablePushStatus(429), true);
  assert.equal(retryablePushStatus(503), true);
  assert.equal(retryablePushStatus(400), false);
  assert.equal(retryablePushStatus(404), false);
  assert.equal(MAX_PUSH_ATTEMPTS, 4);
});
