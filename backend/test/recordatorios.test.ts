import assert from 'node:assert/strict';
import { test } from 'node:test';
import { fireReminder } from '../src/domains/notifications.js';

const recordatorio = {
  id: '33333333-3333-4333-8333-333333333333',
  user_id: '44444444-4444-4444-8444-444444444444',
  title: 'Repasar',
  kind: 'manual',
  ref_id: null,
};

function fakeDeps(publicar: () => Promise<void>) {
  const updates: string[] = [];
  const deps = {
    db: {
      one: async () => recordatorio,
      query: async (sql: string) => {
        if (sql.startsWith('UPDATE')) updates.push(sql);
        return [];
      },
    },
    bus: { publish: publicar },
  } as never;
  return { deps, updates };
}

test('si publicar falla, el recordatorio sigue pendiente para que Scheduler lo reintente', async () => {
  const { deps, updates } = fakeDeps(async () => {
    throw new Error('EventBridge no responde');
  });

  await assert.rejects(fireReminder(deps, recordatorio.id));
  assert.equal(updates.length, 0);
});

test('solo marca enviado después de publicar el aviso', async () => {
  const { deps, updates } = fakeDeps(async () => undefined);

  await fireReminder(deps, recordatorio.id);

  assert.equal(updates.length, 1);
  assert.match(updates[0], /status = 'sent'/);
  assert.match(updates[0], /status = 'pending'/);
});
