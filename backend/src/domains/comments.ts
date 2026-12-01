import { randomUUID } from 'node:crypto';
import { z } from 'zod';
import type { Deps } from '../app/deps.js';
import { forbidden, idParam, notFound, requireUser, route } from '../core/http.js';
import { canReadNote } from './notes.js';

const CommentBody = z.object({ text: z.string().trim().min(1).max(2000) });

async function readable(deps: Deps, noteId: string, userId: string) {
  if (!(await canReadNote(deps.db, noteId, userId))) throw forbidden('No tienes acceso a esta nota');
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
      return { ok: true };
    },
  }),
];
