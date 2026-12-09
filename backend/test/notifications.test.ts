import assert from 'node:assert/strict';
import { test } from 'node:test';
import { notify } from '../src/domains/notifications.js';

test('guardar un aviso encola una entrega Web Push sin retrasar la notificación interna', async () => {
  const queued: Array<{ userId: string; noticeId: string; payload: { title: string; body: string; link?: string } }> = [];
  const deps = {
    notifications: { put: async () => undefined },
    realtime: { publish: async () => undefined },
    push: { enqueue: async (userId: string, noticeId: string, payload: { title: string; body: string; link?: string }) => { queued.push({ userId, noticeId, payload }); } },
  } as never;

  await notify(deps, ['u-1', 'u-1'], { type: 'NoteShared', title: 'Nueva nota', body: 'Ábrela', link: '/notes/n-1' });

  assert.equal(queued.length, 1);
  assert.equal(queued[0]?.userId, 'u-1');
  assert.equal(queued[0]?.payload.link, '/notes/n-1');
  assert.ok(queued[0]?.noticeId);
});
