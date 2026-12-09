// Entradas para AWS Lambda. Usan exactamente las mismas rutas y funciones que el servidor
// y el worker locales; solo cambia cómo llega la petición.
//   http          ← API Gateway HTTP API (payload 2.0)
//   noteWrites    ← SQS note-writes      (ReportBatchItemFailures)
//   domainEvents  ← SQS domain-events    (destino de la regla de EventBridge y de Scheduler)
//   mediaJobs     ← SQS media-jobs       (en AWS la llena la regla "IVS Recording State Change")
import { buildDeps } from '../app/deps.js';
import { execute, matchRoute } from '../app/router.js';
import { applyAndAnnounce } from '../domains/notes.js';
import { handleDomainEvent } from '../domains/notifications.js';
import { processRecording, registerIvsRecording } from '../domains/streams.js';
import { alConectar, alDesconectar, alRecibir } from '../domains/live.js';
import { eachRecord, type SqsEvent } from '../core/lote.js';

// Tipos mínimos para no depender de @types/aws-lambda
interface HttpEvent {
  rawPath: string;
  rawQueryString?: string;
  headers?: Record<string, string>;
  body?: string;
  isBase64Encoded?: boolean;
  requestContext: { http: { method: string }; stage?: string };
}

interface WsEvent {
  requestContext: { routeKey: string; connectionId: string; eventType: 'CONNECT' | 'DISCONNECT' | 'MESSAGE' };
  queryStringParameters?: Record<string, string>;
  body?: string;
}

// Se crean una vez por contenedor de Lambda y se reutilizan entre invocaciones
const deps = buildDeps({ realtime: 'relay' });

export async function http(event: HttpEvent) {
  // La API HTTP se sirve detrás de CloudFront y su WAF. La cabecera se agrega como
  // custom origin header y evita que execute-api pueda usarse como atajo público.
  const secreto = process.env.ORIGEN_SECRETO;
  const origen = Object.fromEntries(Object.entries(event.headers ?? {}).map(([k, v]) => [k.toLowerCase(), v]));
  if (secreto && origen['x-origen-cloudfront'] !== secreto) {
    return { statusCode: 403, headers: { 'content-type': 'application/json' }, body: JSON.stringify({ error: 'forbidden' }) };
  }
  const method = event.requestContext.http.method.toUpperCase();
  // La web y la API comparten origen; OPTIONS se conserva para clientes compatibles.
  if (method === 'OPTIONS') return { statusCode: 204 };
  const stage = event.requestContext.stage && event.requestContext.stage !== '$default' ? `/${event.requestContext.stage}` : '';
  const path = event.rawPath.startsWith(stage) ? event.rawPath.slice(stage.length) || '/' : event.rawPath;
  const match = matchRoute(method, path);
  if (!match) return { statusCode: 404, body: JSON.stringify({ error: 'not_found' }) };
  const raw = event.body ? (event.isBase64Encoded ? Buffer.from(event.body, 'base64').toString() : event.body) : '';
  const headers = origen;
  const res = await execute(match.route, {
    params: match.params,
    query: Object.fromEntries(new URLSearchParams(event.rawQueryString ?? '')),
    headers,
    body: raw ? JSON.parse(raw) : undefined,
  }, deps);
  return { statusCode: res.status, headers: { 'content-type': 'application/json' }, body: JSON.stringify(res.body) };
}

export const noteWrites = (event: SqsEvent) => eachRecord(event, (m) => applyAndAnnounce(deps, m));
export const domainEvents = (event: SqsEvent) => eachRecord(event, (e) => handleDomainEvent(deps, e['detail-type'], e.detail));
export const pushDeliveries = (event: SqsEvent) => eachRecord(event, (job) => deps.push.deliver(job));
export const mediaJobs = (event: SqsEvent) =>
  eachRecord(event, (j) => (j.kind === 'ivs-recording-end' ? registerIvsRecording(deps, j) : processRecording(deps, j.streamId)));

// Entrada única de las Lambdas por dominio: si el evento viene de una cola, la cola decide qué hacer
export async function ws(event: WsEvent) {
  const { eventType, connectionId } = event.requestContext;
  if (eventType === 'CONNECT') return { statusCode: await alConectar(deps, connectionId, event.queryStringParameters?.token) };
  if (eventType === 'DISCONNECT') await alDesconectar(deps, connectionId);
  else await alRecibir(deps, connectionId, event.body ?? '');
  return { statusCode: 200 };
}

function isWsEvent(event: HttpEvent | WsEvent | SqsEvent): event is WsEvent {
  return 'requestContext' in event && 'connectionId' in event.requestContext;
}

export async function handler(event: HttpEvent | WsEvent | SqsEvent) {
  if (isWsEvent(event)) return ws(event);
  if (!('Records' in event)) return http(event);
  const queue = event.Records[0]?.eventSourceARN ?? '';
  if (queue.endsWith('-note-writes')) return noteWrites(event);
  if (queue.endsWith('-domain-events')) return domainEvents(event);
  if (queue.endsWith('-push-deliveries')) return pushDeliveries(event);
  if (queue.endsWith('-media-jobs')) return mediaJobs(event);
  throw new Error(`Cola sin manejador: ${queue}`);
}
