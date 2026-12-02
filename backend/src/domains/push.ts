import { z } from 'zod';
import { route, notFound, requireUser } from '../core/http.js';

const PushSubscription = z.object({
  endpoint: z.string().url(),
  keys: z.object({
    p256dh: z.string().min(1),
    auth: z.string().min(1),
  }),
});

const DeleteSubscription = z.object({ endpoint: z.string().url() });

export const pushRoutes = [
  route({
    method: 'GET',
    path: '/push/key',
    auth: 'user',
    async handler(_req, deps) {
      const publicKey = await deps.push.publicKey();
      if (!publicKey) throw notFound('Web Push no está configurado');
      return { publicKey };
    },
  }),

  route({
    method: 'POST',
    path: '/push/subscriptions',
    auth: 'user',
    body: PushSubscription,
    async handler(req, deps) {
      await deps.social.savePush(requireUser(req).id, req.body as z.infer<typeof PushSubscription>);
      return { status: 201, body: { ok: true } };
    },
  }),

  route({
    method: 'DELETE',
    path: '/push/subscriptions',
    auth: 'user',
    body: DeleteSubscription,
    async handler(req, deps) {
      const body = req.body as z.infer<typeof DeleteSubscription>;
      await deps.social.deletePush(requireUser(req).id, body.endpoint);
      return { ok: true };
    },
  }),
];
