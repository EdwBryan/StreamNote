// Servidor de video.
// Local: MediaMTX recibe WebRTC (WHIP) desde el navegador, lo reparte por WebRTC (WHEP) y HLS
//        y graba a disco. Cada petición de emitir o ver pasa por /internal/media/auth.
// AWS:   Amazon IVS. Un canal privado y una sala de IVS Chat por anfitrión; se emite con OBS
//        por RTMPS y se ve con un token firmado. IVS avisa el fin de cada grabación.
import { readdir, stat } from 'node:fs/promises';
import { createPrivateKey, createSign, type KeyObject } from 'node:crypto';
import { join } from 'node:path';
import { SignJWT } from 'jose';
import { IvsClient, CreateChannelCommand, GetStreamCommand, ListStreamKeysCommand, GetStreamKeyCommand, ChannelNotBroadcasting } from '@aws-sdk/client-ivs';
import { IvschatClient, CreateRoomCommand, CreateChatTokenCommand, SendEventCommand } from '@aws-sdk/client-ivschat';
import { SSMClient, GetParameterCommand } from '@aws-sdk/client-ssm';
import type { Config } from '../config.js';
import type { Db } from './db.js';

export interface PathState {
  publishing: boolean;
  viewers: number;
}

/** Cómo emite el anfitrión: desde el navegador (local) o con OBS (IVS). */
export type PublishInfo = { kind: 'webrtc'; url: string } | { kind: 'rtmps'; server: string; streamKey: string };
/** Cómo ve el espectador: WebRTC (local) o el reproductor de IVS. */
export type PlayInfo = { kind: 'webrtc'; webrtc: string; hls: string } | { kind: 'ivs'; url: string };
export type ChatToken = { endpoint: string; token: string };

export interface MediaServer {
  /** IVS avisa solo cuándo termina una grabación; en local la procesa el worker. */
  readonly announcesRecordings: boolean;
  /** Ruta del directo: una por directo en local; el canal del anfitrión en IVS. */
  pathFor(hostId: string, sessionId: string): Promise<string>;
  publish(path: string, token: string): Promise<PublishInfo>;
  play(path: string, token: string): Promise<PlayInfo>;
  /** null: el chat va por el WebSocket de la app. */
  chatToken(path: string, user: { id: string; name: string }): Promise<ChatToken | null>;
  /** Avisa a la sala del directo (en local ya lo hace el WebSocket de la app). */
  announce(path: string, event: 'module_shared' | 'stream_ended'): Promise<void>;
  state(path: string): Promise<PathState>;
  recordingFiles(path: string): Promise<string[]>;
  /** Cookies firmadas para ver una grabación en HLS por CloudFront (vacío en local). */
  recordingCookies(prefix: string): Promise<Record<string, string>>;
}

export class MediaMtx implements MediaServer {
  readonly announcesRecordings = false;
  constructor(private cfg: Config) {}

  async pathFor(_hostId: string, sessionId: string) {
    return `s_${sessionId.replaceAll('-', '')}`;
  }

  async publish(path: string, token: string): Promise<PublishInfo> {
    return { kind: 'webrtc', url: `${this.cfg.media.publicWebrtcUrl}/${path}/whip?token=${encodeURIComponent(token)}` };
  }

  async play(path: string, token: string): Promise<PlayInfo> {
    const t = encodeURIComponent(token);
    return {
      kind: 'webrtc',
      webrtc: `${this.cfg.media.publicWebrtcUrl}/${path}/whep?token=${t}`,
      hls: `${this.cfg.media.publicHlsUrl}/${path}/index.m3u8?token=${t}`,
    };
  }

  async chatToken() {
    return null;
  }

  async announce() {}

  async recordingCookies() {
    return {};
  }

  async state(path: string): Promise<PathState> {
    const res = await fetch(`${this.cfg.media.apiUrl}/v3/paths/get/${path}`);
    if (res.status === 404) return { publishing: false, viewers: 0 };
    if (!res.ok) throw new Error(`MediaMTX respondió ${res.status}`);
    const body = (await res.json()) as { ready?: boolean; readers?: unknown[] };
    return { publishing: !!body.ready, viewers: body.readers?.length ?? 0 };
  }

  async recordingFiles(path: string) {
    const dir = join(this.cfg.media.recordingsDir, path);
    try {
      const names = (await readdir(dir)).filter((n) => n.endsWith('.mp4')).sort();
      const files: string[] = [];
      for (const n of names) {
        const full = join(dir, n);
        if ((await stat(full)).size > 0) files.push(full);
      }
      return files;
    } catch {
      return [];
    }
  }
}

interface Channel {
  user_id: string;
  channel_arn: string;
  ingest_endpoint: string;
  playback_url: string;
  room_arn: string;
}

export class Ivs implements MediaServer {
  readonly announcesRecordings = true;
  private ivs: IvsClient;
  private chat: IvschatClient;
  private key?: Promise<KeyObject>;
  private cdnKey?: Promise<string>;
  private states = new Map<string, { at: number; value: PathState }>();

  constructor(private cfg: Config, private db: Db) {
    this.ivs = new IvsClient({ region: cfg.aws.region });
    this.chat = new IvschatClient({ region: cfg.aws.region });
  }

  private async channel(arn: string) {
    const c = await this.db.one<Channel>('SELECT * FROM stream_channels WHERE channel_arn = :a', { a: arn });
    if (!c) throw new Error(`Canal de IVS desconocido: ${arn}`);
    return c;
  }

  // El canal y la sala se crean la primera vez que alguien transmite; luego se reutilizan
  async pathFor(hostId: string) {
    const existing = await this.db.one<Channel>('SELECT * FROM stream_channels WHERE user_id = :u::uuid', { u: hostId });
    if (existing) return existing.channel_arn;
    const { prefix, tags, recordingConfigArn } = this.cfg.media.ivs;
    const name = `${prefix}-${hostId}`;
    const { channel } = await this.ivs.send(
      new CreateChannelCommand({ name, type: 'STANDARD', latencyMode: 'LOW', authorized: true, recordingConfigurationArn: recordingConfigArn, tags }),
    );
    const room = await this.chat.send(new CreateRoomCommand({ name, tags }));
    await this.db.query(
      `INSERT INTO stream_channels (user_id, channel_arn, ingest_endpoint, playback_url, room_arn)
       VALUES (:u::uuid, :c, :i, :p, :r) ON CONFLICT (user_id) DO NOTHING`,
      { u: hostId, c: channel!.arn!, i: channel!.ingestEndpoint!, p: channel!.playbackUrl!, r: room.arn! },
    );
    return (await this.db.one<Channel>('SELECT * FROM stream_channels WHERE user_id = :u::uuid', { u: hostId }))!.channel_arn;
  }

  async publish(path: string): Promise<PublishInfo> {
    const c = await this.channel(path);
    const { streamKeys } = await this.ivs.send(new ListStreamKeysCommand({ channelArn: path }));
    const { streamKey } = await this.ivs.send(new GetStreamKeyCommand({ arn: streamKeys![0].arn! }));
    return { kind: 'rtmps', server: `rtmps://${c.ingest_endpoint}:443/app/`, streamKey: streamKey!.value! };
  }

  // Token de reproducción del canal privado (RNF-14): solo sirve desde la web y vence en 10 minutos
  async play(path: string): Promise<PlayInfo> {
    const c = await this.channel(path);
    const token = await new SignJWT({ 'aws:channel-arn': path, 'aws:access-control-allow-origin': this.cfg.webOrigin })
      .setProtectedHeader({ alg: 'ES384', typ: 'JWT' })
      .setExpirationTime('10m')
      .sign(await this.signingKey());
    return { kind: 'ivs', url: `${c.playback_url}?token=${token}` };
  }

  async chatToken(path: string, user: { id: string; name: string }) {
    const c = await this.channel(path);
    const { token } = await this.chat.send(
      new CreateChatTokenCommand({ roomIdentifier: c.room_arn, userId: user.id, capabilities: ['SEND_MESSAGE'], sessionDurationInMinutes: 180, attributes: { name: user.name } }),
    );
    return { endpoint: `wss://edge.ivschat.${this.cfg.aws.region}.amazonaws.com`, token: token! };
  }

  // Solo el nombre del evento (máx. 1 KB): la web pide el detalle a la API
  async announce(path: string, event: string) {
    const c = await this.channel(path);
    await this.chat.send(new SendEventCommand({ roomIdentifier: c.room_arn, eventName: event }));
  }

  // Cada espectador pregunta cada 10 s: se guarda unos segundos para no llegar al límite de la API
  async state(path: string): Promise<PathState> {
    const hit = this.states.get(path);
    if (hit && Date.now() - hit.at < 5000) return hit.value;
    let value: PathState;
    try {
      const { stream } = await this.ivs.send(new GetStreamCommand({ channelArn: path }));
      value = { publishing: stream?.state === 'LIVE', viewers: stream?.viewerCount ?? 0 };
    } catch (e) {
      if (!(e instanceof ChannelNotBroadcasting)) throw e;
      value = { publishing: false, viewers: 0 };
    }
    this.states.set(path, { at: Date.now(), value });
    return value;
  }

  async recordingFiles() {
    return [];
  }

  // Política de CloudFront: todo lo que hay bajo el prefijo de la grabación, por 6 horas
  async recordingCookies(prefix: string) {
    const exp = Math.floor(Date.now() / 1000) + 6 * 3600;
    const policy = JSON.stringify({ Statement: [{ Resource: `${this.cfg.webOrigin}/${prefix}/*`, Condition: { DateLessThan: { 'AWS:EpochTime': exp } } }] });
    this.cdnKey ??= this.param(this.cfg.media.ivs.recordingsKeyParam);
    const signature = createSign('RSA-SHA1').update(policy).sign(await this.cdnKey, 'base64');
    const safe = (b64: string) => b64.replaceAll('+', '-').replaceAll('=', '_').replaceAll('/', '~');
    return {
      'CloudFront-Policy': safe(Buffer.from(policy).toString('base64')),
      'CloudFront-Signature': safe(signature),
      'CloudFront-Key-Pair-Id': this.cfg.media.ivs.recordingsKeyPairId,
    };
  }

  private param(name: string) {
    return new SSMClient({ region: this.cfg.aws.region })
      .send(new GetParameterCommand({ Name: name, WithDecryption: true }))
      .then((r) => r.Parameter!.Value!);
  }

  private signingKey() {
    this.key ??= this.param(this.cfg.media.ivs.playbackKeyParam).then((pem) => createPrivateKey(pem));
    return this.key;
  }
}
