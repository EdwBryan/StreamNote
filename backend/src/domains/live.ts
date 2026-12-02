import type { Deps } from '../app/deps.js';
import { canReadNote } from './notes.js';

export const MAX_PERSONAS_POR_NOTA = 6;

type LiveDeps = Pick<Deps, 'auth' | 'db' | 'social' | 'realtime'>;
type DirectRealtime = { sendTo?(connectionId: string, msg: unknown): Promise<void> };

async function sendTo(deps: LiveDeps, connectionId: string, msg: unknown) {
  const realtime = deps.realtime as typeof deps.realtime & DirectRealtime;
  if (realtime.sendTo) await realtime.sendTo(connectionId, msg);
}

async function publishPresence(deps: LiveDeps, channel: string) {
  if (!channel.startsWith('note:')) return;
  const names = [...new Set((await deps.social.connections(channel)).map((connection) => connection.userName))];
  await deps.realtime.publish({ channel, type: 'note.presence', data: { names } });
}

/** ¿Este usuario puede escuchar este canal? */
export async function puedeEscuchar(deps: Pick<Deps, 'db'>, userId: string, channel: string): Promise<boolean> {
  const user = /^user:([0-9a-f-]{36})$/i.exec(channel);
  if (user) return user[1] === userId;
  const note = /^note:([0-9a-f-]{36})$/i.exec(channel);
  return !!note && canReadNote(deps.db, note[1], userId);
}

/** Devuelve 200 para aceptar el handshake o 401 para rechazarlo. */
export async function alConectar(deps: LiveDeps, connectionId: string, token: string | undefined) {
  const user = await deps.auth.verify(token);
  if (!user) return 401;
  const liveUser = { id: user.id, name: user.name };
  await deps.social.saveConnection(connectionId, liveUser);
  await deps.social.listen(connectionId, `user:${user.id}`, liveUser);
  return 200;
}

export async function alRecibir(deps: LiveDeps, connectionId: string, body: string) {
  let message: { type?: string; channel?: string };
  try {
    message = JSON.parse(body) as { type?: string; channel?: string };
  } catch {
    return;
  }
  if (message.type === 'ping') return;
  if ((message.type !== 'subscribe' && message.type !== 'unsubscribe') || !message.channel) return;

  const meta = await deps.social.connection(connectionId);
  if (!meta) return;
  const user = { id: meta.userId, name: meta.userName };
  const channel = message.channel;
  if (!channel.startsWith('note:')) return;

  if (message.type === 'unsubscribe') {
    await deps.social.unlisten(connectionId, channel);
    await publishPresence(deps, channel);
    return;
  }

  if (!(await puedeEscuchar(deps, user.id, channel))) {
    await sendTo(deps, connectionId, { channel, type: 'error', data: { code: 'forbidden' } });
    return;
  }
  if ((await deps.social.connections(channel)).length >= MAX_PERSONAS_POR_NOTA) {
    await sendTo(deps, connectionId, { channel, type: 'error', data: { code: 'note_full' } });
    return;
  }
  await deps.social.listen(connectionId, channel, user);
  await publishPresence(deps, channel);
}

export async function alDesconectar(deps: LiveDeps, connectionId: string) {
  const channels = await deps.social.dropConnection(connectionId);
  for (const channel of channels.filter((channel) => channel.startsWith('note:'))) await publishPresence(deps, channel);
}
