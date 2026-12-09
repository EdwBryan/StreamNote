import { randomUUID } from 'node:crypto';
import * as webpush from 'web-push';
import { SSMClient, GetParameterCommand } from '@aws-sdk/client-ssm';
import type { Config } from '../config.js';
import { Queue } from './aws.js';
import { SocialStore, type PushDelivery, type PushPayload } from './social.js';

export const MAX_PUSH_ATTEMPTS = 4;
const DELIVERY_DAYS = 90;

export interface PushDeliveryJob {
  userId: string;
  deliveryId: string;
}

export function retryablePushStatus(status: number | undefined) {
  return status === undefined || status === 429 || status >= 500;
}

export class PushSender {
  private ready?: Promise<{ publicKey: string } | null>;

  constructor(private cfg: Config, private social: SocialStore, private queue: Queue) {}

  /** Lee las llaves una sola vez por contenedor de Lambda: cada lectura a Parameter Store suma tiempo. */
  private init() {
    this.ready ??= (async () => {
      let { publicKey, privateKey } = this.cfg.push;
      if (this.cfg.push.privateParam) {
        const ssm = new SSMClient({ region: this.cfg.aws.region });
        const get = async (Name: string) => (await ssm.send(new GetParameterCommand({ Name, WithDecryption: true }))).Parameter?.Value ?? '';
        [publicKey, privateKey] = await Promise.all([get(this.cfg.push.publicParam), get(this.cfg.push.privateParam)]);
      }
      if (!publicKey || !privateKey) return null;
      webpush.setVapidDetails(this.cfg.push.subject, publicKey, privateKey);
      return { publicKey };
    })();
    return this.ready;
  }

  async publicKey() {
    return (await this.init())?.publicKey ?? null;
  }

  /** Crea una entrega por navegador y la deja a cargo de SQS antes de llamar al proveedor. */
  async enqueue(userId: string, noticeId: string, payload: PushPayload) {
    if (!(await this.init())) return 0;
    const subs = await this.social.pushSubs(userId);
    for (const { sub } of subs) {
      const id = randomUUID();
      const delivery: PushDelivery = {
        id,
        noticeId,
        sub,
        payload,
        status: 'queued',
        attempts: 0,
        createdAt: new Date().toISOString(),
        expiresAt: Math.floor(Date.now() / 1000) + DELIVERY_DAYS * 24 * 60 * 60,
      };
      await this.social.createPushDelivery(userId, delivery);
      await this.queue.send(this.cfg.resources.pushDeliveriesQueueUrl, { userId, deliveryId: id } satisfies PushDeliveryJob);
    }
    return subs.length;
  }

  /**
   * El error se propaga para que ReportBatchItemFailures o el worker devuelvan el
   * mensaje a SQS. Cada intento se guarda antes de contactar al proveedor.
   */
  async deliver(job: PushDeliveryJob) {
    // El consumidor puede ejecutarse en otro contenedor de Lambda que quien encoló el
    // aviso; por eso también inicializa VAPID aquí.
    if (!(await this.init())) return;
    const delivery = await this.social.pushDelivery(job.userId, job.deliveryId);
    if (!delivery || ['delivered', 'expired', 'failed'].includes(delivery.status)) return;

    const started = await this.social.startPushAttempt(job.userId, job.deliveryId);
    if (!started) return;

    try {
      await webpush.sendNotification(started.sub, JSON.stringify(started.payload), { TTL: 3600 });
      await this.social.finishPushDelivery(job.userId, job.deliveryId, 'delivered');
    } catch (error) {
      const status = (error as { statusCode?: number }).statusCode;
      const message = error instanceof Error ? error.message : String(error);
      if (status === 404 || status === 410) {
        await this.social.deletePush(job.userId, started.sub.endpoint);
        await this.social.finishPushDelivery(job.userId, job.deliveryId, 'expired', message);
        return;
      }

      const final = !retryablePushStatus(status) || started.attempts >= MAX_PUSH_ATTEMPTS;
      if (final) {
        await this.social.finishPushDelivery(job.userId, job.deliveryId, 'failed', message);
        console.error('Aviso sin entregar por Web Push', { deliveryId: job.deliveryId, status, attempts: started.attempts });
        if (retryablePushStatus(status)) throw error;
        return;
      }
      throw error;
    }
  }
}
