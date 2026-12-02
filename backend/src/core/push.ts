import * as webpush from 'web-push';
import { SSMClient, GetParameterCommand } from '@aws-sdk/client-ssm';
import type { Config } from '../config.js';
import { SocialStore } from './social.js';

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

  async send(userId: string, payload: { title: string; body: string; link?: string }) {
    if (!(await this.init())) return;
    for (const { sub } of await this.social.pushSubs(userId)) {
      try {
        await webpush.sendNotification(sub, JSON.stringify(payload), { TTL: 3600 });
      } catch (e) {
        // 404 o 410: el usuario quitó el permiso o la suscripción venció → se borra
        const status = (e as { statusCode?: number }).statusCode;
        if (status === 404 || status === 410) await this.social.deletePush(userId, sub.endpoint);
        else console.warn('Web Push falló', status);
      }
    }
  }
}
