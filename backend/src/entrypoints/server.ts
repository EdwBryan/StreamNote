// API local: Fastify sirve las mismas rutas que en AWS sirve API Gateway + Lambda,
// y además mantiene los WebSocket del tiempo real.
import Fastify from 'fastify';
import cors from '@fastify/cors';
import websocket from '@fastify/websocket';
import { buildDeps } from '../app/deps.js';
import { execute, routes } from '../app/router.js';
import { canView } from '../domains/access.js';
import { MAX_PERSONAS_POR_NOTA, puedeEscuchar } from '../domains/live.js';
import type { RealtimeMessage } from '../core/realtime.js';

const deps = buildDeps({ realtime: 'hub' });
const hub = deps.hub!;
const app = Fastify({ logger: { level: process.env.LOG_LEVEL ?? 'info' } });
const noteWatchers = new Map<string, Map<object, string>>();

async function publishPresence(channel: string) {
  const names = [...new Set(noteWatchers.get(channel)?.values() ?? [])];
  await hub.publish({ channel, type: 'note.presence', data: { names } });
}

async function removeNoteWatcher(socket: object, channel: string) {
  hub.unsubscribe(channel, socket as any);
  const watchers = noteWatchers.get(channel);
  watchers?.delete(socket);
  if (watchers?.size === 0) noteWatchers.delete(channel);
  await publishPresence(channel);
}

await app.register(cors, { origin: deps.cfg.webOrigin.split(','), methods: ['GET', 'POST', 'PUT', 'PATCH', 'DELETE'] });
await app.register(websocket);

for (const r of routes) {
  app.route({
    method: r.method,
    url: r.path,
    handler: async (req, reply) => {
      const res = await execute(
        r,
        {
          params: req.params as Record<string, string>,
          query: req.query as Record<string, string>,
          headers: req.headers as Record<string, string>,
          body: req.body,
        },
        deps,
        (e) => req.log.error(e),
      );
      return reply.status(res.status).send(res.body);
    },
  });
}

app.get('/health', async () => ({ ok: true, stage: deps.cfg.stage }));

// El worker reenvía aquí los mensajes en tiempo real
app.post('/internal/realtime', async (req, reply) => {
  if (req.headers['x-internal-secret'] !== deps.cfg.realtime.internalSecret) return reply.status(403).send();
  await hub.publish(req.body as RealtimeMessage);
  return { ok: true };
});

// WebSocket: canal personal automático + suscripción a directos que el usuario puede ver
app.get('/ws', { websocket: true }, async (socket, req) => {
  const user = await deps.auth.verify((req.query as Record<string, string>).token);
  if (!user) {
    socket.close(4401, 'unauthorized');
    return;
  }
  hub.subscribe(`user:${user.id}`, socket);
  socket.on('message', async (raw: Buffer) => {
    try {
      const msg = JSON.parse(raw.toString()) as { type: string; channel?: string };
      if (msg.type === 'ping') return socket.send(JSON.stringify({ type: 'pong' }));
      const channel = msg.channel ?? '';
      const note = /^note:([0-9a-f-]{36})$/i.test(channel);
      if (note) {
        if (msg.type === 'unsubscribe') return void (await removeNoteWatcher(socket, channel));
        if (msg.type !== 'subscribe') return;
        if (!(await puedeEscuchar(deps, user.id, channel))) {
          socket.send(JSON.stringify({ channel, type: 'error', data: { code: 'forbidden' } }));
          return;
        }
        const watchers = noteWatchers.get(channel);
        if (!watchers?.has(socket) && hub.count(channel) >= MAX_PERSONAS_POR_NOTA) {
          socket.send(JSON.stringify({ channel, type: 'error', data: { code: 'note_full' } }));
          return;
        }
        hub.subscribe(channel, socket);
        if (!noteWatchers.has(channel)) noteWatchers.set(channel, new Map());
        noteWatchers.get(channel)!.set(socket, user.name);
        await publishPresence(channel);
        return;
      }
      const m = /^stream:([0-9a-f-]{36})$/.exec(channel);
      if (!m) return;
      if (msg.type === 'unsubscribe') return hub.unsubscribe(channel, socket);
      if (msg.type === 'subscribe') {
        const s = await deps.db.one<{ community_id: string }>('SELECT community_id FROM stream_sessions WHERE id = :id::uuid', { id: m[1] });
        if (s && (await canView(deps.db, s.community_id, user.id))) {
          hub.subscribe(channel, socket);
          socket.send(JSON.stringify({ channel, type: 'subscribed', data: null }));
        }
      }
    } catch (e) {
      req.log.warn(e, 'mensaje WebSocket inválido');
    }
  });
  socket.on('close', () => {
    const watched = [...noteWatchers.entries()].filter(([, watchers]) => watchers.has(socket)).map(([channel]) => channel);
    hub.drop(socket);
    void Promise.all(watched.map((channel) => removeNoteWatcher(socket, channel)));
  });
});

const close = async () => {
  await app.close();
  await deps.db.close();
  process.exit(0);
};
process.on('SIGTERM', close);
process.on('SIGINT', close);

await app.listen({ port: deps.cfg.port, host: '0.0.0.0' });
