import assert from 'node:assert/strict';
import { test } from 'node:test';
import { MAX_PERSONAS_POR_NOTA, alConectar, alRecibir, puedeEscuchar } from '../src/domains/live.js';

const user = { id: '11111111-1111-4111-8111-111111111111', name: 'Ana', email: 'ana@example.test' };
const noteId = '22222222-2222-4222-8222-222222222222';

function fakeDeps() {
  const meta = new Map<string, { userId: string; userName: string; channels: string[] }>();
  const channels = new Map<string, Array<{ connectionId: string; userId: string; userName: string }>>();
  const sent: unknown[] = [];
  const published: unknown[] = [];
  const social = {
    async saveConnection(connectionId: string, u: typeof user) {
      meta.set(connectionId, { userId: u.id, userName: u.name, channels: [] });
    },
    async listen(connectionId: string, channel: string, u: typeof user) {
      const connection = meta.get(connectionId)!;
      if (!connection.channels.includes(channel)) connection.channels.push(channel);
      const list = channels.get(channel) ?? [];
      if (!list.some((item) => item.connectionId === connectionId)) list.push({ connectionId, userId: u.id, userName: u.name });
      channels.set(channel, list);
    },
    async unlisten(connectionId: string, channel: string) {
      meta.get(connectionId)!.channels = meta.get(connectionId)!.channels.filter((item) => item !== channel);
      channels.set(channel, (channels.get(channel) ?? []).filter((item) => item.connectionId !== connectionId));
    },
    async connections(channel: string) {
      return channels.get(channel) ?? [];
    },
    async connection(connectionId: string) {
      return meta.get(connectionId) ?? null;
    },
    async dropConnection(connectionId: string) {
      const connection = meta.get(connectionId);
      meta.delete(connectionId);
      return connection?.channels ?? [];
    },
  };
  return {
    sent,
    channels,
    deps: {
      auth: { verify: async (token: string | undefined) => (token === 'valid' ? user : null) },
      social,
      realtime: { publish: async (message: unknown) => void published.push(message), sendTo: async (_id: string, message: unknown) => void sent.push(message) },
      db: {
        one: async () => ({ id: noteId, owner_id: user.id, title: 'Nota', version: '1', stream_id: null, updated_at: '', folder_id: null, community_id: null, locked: false }),
        query: async () => [],
      },
    },
  };
}

test('user: propio sí y user: de otra persona no', async () => {
  const { deps } = fakeDeps();
  assert.equal(await puedeEscuchar(deps as any, user.id, `user:${user.id}`), true);
  assert.equal(await puedeEscuchar(deps as any, user.id, 'user:33333333-3333-4333-8333-333333333333'), false);
});

test('con seis conexiones a una nota, la séptima recibe note_full', async () => {
  const { deps, channels, sent } = fakeDeps();
  await alConectar(deps as any, 'new', 'valid');
  channels.set(
    `note:${noteId}`,
    Array.from({ length: MAX_PERSONAS_POR_NOTA }, (_, index) => ({ connectionId: `old-${index}`, userId: user.id, userName: user.name })),
  );
  await alRecibir(deps as any, 'new', JSON.stringify({ type: 'subscribe', channel: `note:${noteId}` }));
  assert.deepEqual(sent, [{ channel: `note:${noteId}`, type: 'error', data: { code: 'note_full' } }]);
});

test('un token inválido en alConectar devuelve 401', async () => {
  const { deps } = fakeDeps();
  assert.equal(await alConectar(deps as any, 'conn', 'invalid'), 401);
});
