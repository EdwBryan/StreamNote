import * as webpush from 'web-push';
import { SSMClient, GetParameterCommand } from '@aws-sdk/client-ssm';
import type { Config } from '../config.js';
import { SocialStore } from './social.js';

const REINTENTOS = [500, 1000, 2000];

export class PushSender {
  private ready?: Promise<{ publicKey: string } | null>;
  constructor(private cfg: Config, private social: SocialStore) {}

  /** Lee las llaves una sola vez por contenedor de Lambda: cada lectura a Parameter Store suma tiempo */
  private init() {
    this.ready ??= (async () => {
      let { publicKey, privateKey } = this.cfg.push;
      if (this.cfg.push.privateParam) {
        const ssm = new SSMClient({ region: this.cfg.aws.region });
        const get = async (Name: string) => (await ssm.send(new GetParameterCommand({ Name, WithDecryption: true }))).Parameter?.Value ?? '';
        [publicKey, privateKey] = await Promise.all([get(this.cfg.push.publicParam), get(this.cfg.push.privateParam)]);
      }
      if (!publicKey || !privateKey) return null; // sin llaves: Web Push apagado, el resto sigue
      webpush.setVapidDetails(this.cfg.push.subject, publicKey, privateKey);
      return { publicKey };
    })();
    return this.ready;
  }

  async publicKey() { return (await this.init())?.publicKey ?? null; }

  /** Envía a cada navegador del usuario. Devuelve cuántos envíos fallaron después de los reintentos. */
  async send(userId: string, payload: { title: string; body: string; link?: string }) {
    if (!(await this.init())) return 0;
    const subs = await this.social.pushSubs(userId);
    const resultados = await Promise.all(subs.map(({ sub }) => this.sendWithRetry(userId, sub, JSON.stringify(payload))));
    return resultados.filter((ok) => !ok).length;
  }

  // RNF-11: hasta 3 reintentos (0,5 s, 1 s y 2 s). Se hacen aquí y no reintentando el mensaje de la cola,
  // para no repetir el aviso a quienes ya lo recibieron.
  private async sendWithRetry(userId: string, sub: webpush.PushSubscription, body: string) {
    for (let intento = 0; intento <= REINTENTOS.length; intento++) {
      try {
        await webpush.sendNotification(sub, body, { TTL: 3600 });
        return true;
      } catch (e) {
        const status = (e as { statusCode?: number }).statusCode;
        // 404 o 410: el usuario quitó el permiso o la suscripción venció → se borra, no es un fallo
        if (status === 404 || status === 410) {
          await this.social.deletePush(userId, sub.endpoint);
          return true;
        }
        // Otro 4xx (salvo 429) no se arregla reintentando
        const reintentable = status === undefined || status === 429 || status >= 500;
        if (!reintentable || intento === REINTENTOS.length) {
          console.error('Web Push falló', { status, intentos: intento + 1 });
          return false;
        }
        await new Promise((r) => setTimeout(r, REINTENTOS[intento]));
      }
    }
    return false;
  }
}
