import { useCallback, useEffect, useState, type FormEvent } from 'react';
import { api, loadSession, realtime } from '../api';

type Comment = { id: string; authorId: string; authorName: string; text: string; createdAt: string };

export function Comments({ noteId, isOwner }: { noteId: string; isOwner: boolean }) {
  const [items, setItems] = useState<Comment[]>([]);
  const [text, setText] = useState('');
  const [error, setError] = useState('');
  const user = loadSession()?.user;

  const refresh = useCallback(() => {
    api<Comment[]>('GET', `/notes/${noteId}/comments`)
      .then(setItems)
      .catch(() => setError('No se pudieron cargar los comentarios.'));
  }, [noteId]);

  useEffect(() => {
    refresh();
    return realtime.listen((m) => {
      if (m.channel === `note:${noteId}` && m.type === 'note.social' && m.data?.kind === 'comments') refresh();
    });
  }, [noteId, refresh]);

  const send = async (event: FormEvent) => {
    event.preventDefault();
    if (!text.trim()) return;
    try {
      const item = await api<Comment>('POST', `/notes/${noteId}/comments`, { text });
      setItems((old) => (old.some((c) => c.id === item.id) ? old : [...old, item]));
      setText('');
    } catch (e) {
      setError(e instanceof Error ? e.message : 'No se pudo comentar');
    }
  };

  const remove = async (id: string) => {
    await api('DELETE', `/notes/${noteId}/comments/${id}`);
    setItems((old) => old.filter((item) => item.id !== id));
  };

  return (
    <section className="note-comments">
      <h2>Comentarios</h2>
      {error && <p className="error">{error}</p>}
      {items.length === 0 ? (
        <p className="muted">Aún no hay comentarios.</p>
      ) : (
        <ul>
          {items.map((item) => (
            <li key={item.id}>
              <strong>{item.authorName}</strong> {item.text}{' '}
              {(isOwner || item.authorId === user?.id) && (
                <button type="button" onClick={() => void remove(item.id)}>
                  Borrar
                </button>
              )}
            </li>
          ))}
        </ul>
      )}
      <form onSubmit={(event) => void send(event)}>
        <textarea value={text} maxLength={2000} placeholder="Escribe un comentario" onChange={(e) => setText(e.target.value)} />
        <button>Comentar</button>
      </form>
    </section>
  );
}
