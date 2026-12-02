import assert from 'node:assert/strict';
import { test } from 'node:test';
import { base64UrlABytes } from '../src/vapid.ts';

test('convierte una llave base64url a los bytes que espera PushManager', () => {
  assert.deepEqual(Array.from(base64UrlABytes('AQI-_w')), [1, 2, 62, 255]);
});
