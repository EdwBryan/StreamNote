import { randomUUID } from 'node:crypto';
import { z } from 'zod';
import type { Deps } from '../app/deps.js';
import { badRequest, forbidden, idParam, notFound, requireUser, route } from '../core/http.js';
import { isReactionType, reactionTypes, type ReactionType } from '../core/social.js';
import { canReadNote } from './notes.js';

const CommentBody = z.object({ text: z.string().trim().min(1).max(2000) });
const ReactionParam = z.enum(reactionTypes);

async function readable(deps: Deps, noteId: string, userId: string) {
  if (!(await canReadNote(deps.db, noteId, userId))) throw forbidden('No tienes acceso a esta nota');
}

// Quienes tienen la nota abierta vuelven a pedir comentarios y reacciones
function announce(deps: Deps, noteId: string, kind: 'comments' | 'reactions') {
  return deps.realtime.publish({ channel: `note:${noteId}`, type: 'note.social', data: { kind } }).catch(() => undefined);
}

async function noteInfo(deps: Deps, noteId: string) {
  const note = await deps.db.one<{ owner_id: string; title: string }>(
    'SELECT owner_id, title FROM notes WHERE id = :id::uuid AND deleted_at IS NULL', { id: noteId },
  );
  if (!note) throw notFound('La nota no existe');
  return note;
}

export const commentRoutes = [
  route({
    method: 'GET', path: '/notes/:id/reactions', auth: 'user',
    async handler(req, deps) { const user = requireUser(req); const noteId = idParam(req); await readable(deps, noteId, user.id); return deps.social.reactions(noteId, user.id); },
  }),
  route({
    method: 'PUT', path: '/notes/:id/reactions/:type', auth: 'user',
    async handler(req, deps) { const user = requireUser(req); const noteId = idParam(req); await readable(deps, noteId, user.id); const parsed = ReactionParam.safeParse(req.params.type); if (!parsed.success || !isReactionType(req.params.type)) throw badRequest('Tipo de reacción no válido'); const active = await deps.social.toggleReaction(noteId, parsed.data as ReactionType, user.id); await announce(deps, noteId, 'reactions'); return { type: parsed.data, active, ...(await deps.social.reactions(noteId, user.id)) }; },
  }),
  route({
    method: 'GET', path: '/notes/:id/comments', auth: 'user',
    async handler(req, deps) {
      const user = requireUser(req); const noteId = idParam(req);
      await readable(deps, noteId, user.id);
      return deps.social.comments(noteId);
    },
  }),
  route({
    method: 'POST', path: '/notes/:id/comments', auth: 'user', body: CommentBody,
    async handler(req, deps) {
      const user = requireUser(req); const noteId = idParam(req);
      await readable(deps, noteId, user.id);
      const note = await noteInfo(deps, noteId);
      const comment = { id: randomUUID(), noteId, authorId: user.id, authorName: user.name, text: (req.body as z.infer<typeof CommentBody>).text, createdAt: new Date().toISOString() };
      await deps.social.addComment(noteId, comment);
      await announce(deps, noteId, 'comments');
      await deps.bus.publish('NoteCommented', { noteId, noteTitle: note.title, ownerId: note.owner_id, authorId: user.id, authorName: user.name });
      return { status: 201, body: comment };
    },
  }),
  route({
    method: 'DELETE', path: '/notes/:id/comments/:commentId', auth: 'user',
    async handler(req, deps) {
      const user = requireUser(req); const noteId = idParam(req);
      await readable(deps, noteId, user.id);
      const comment = (await deps.social.comments(noteId)).find((item) => item.id === req.params.commentId);
      if (!comment) throw notFound('El comentario no existe');
      const note = await noteInfo(deps, noteId);
      if (comment.authorId !== user.id && note.owner_id !== user.id) throw forbidden('Solo el autor o el dueño puede borrar este comentario');
      await deps.social.deleteComment(noteId, comment.id);
      await announce(deps, noteId, 'comments');
      return { ok: true };
    },
  }),
];
