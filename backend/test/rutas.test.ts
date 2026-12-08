// RNF-14: toda ruta privada exige sesión. Solo quedan abiertas las que no son para usuarios.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { execute, routes } from '../src/app/router.js';

// Sin sesión: el verificador de tokens no reconoce a nadie
const deps = { auth: { verify: async () => null }, cfg: { realtime: { internalSecret: 'secreto' } } } as never;
const sinSesion = { params: {}, query: {}, headers: {}, body: {} };

test('solo quedan abiertas el inicio de sesión local y el aviso interno del servidor de video', () => {
  const abiertas = routes.filter((r) => r.auth !== 'user').map((r) => `${r.method} ${r.path}`).sort();
  assert.deepEqual(abiertas, ['POST /auth/dev-login', 'POST /internal/media/auth']);
});

test('cada ruta privada responde 401 sin sesión', async () => {
  const privadas = routes.filter((r) => r.auth === 'user');
  assert.ok(privadas.length > 50, `se esperaban más de 50 rutas privadas, hay ${privadas.length}`);
  for (const r of privadas) {
    const res = await execute(r, sinSesion, deps, () => undefined);
    assert.equal(res.status, 401, `${r.method} ${r.path} respondió ${res.status}`);
  }
});

test('el aviso interno del servidor de video rechaza a quien no trae un token válido', async () => {
  const interna = routes.find((r) => r.path === '/internal/media/auth')!;
  const res = await execute(interna, sinSesion, deps, () => undefined);
  assert.equal(res.status, 401);
});
