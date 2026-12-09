import { useCallback, useEffect, useState } from 'react';
import { api, realtime } from '../api';

const reactions = [
  { type: 'like', emoji: '👍' },
  { type: 'love', emoji: '❤️' },
  { type: 'idea', emoji: '💡' },
  { type: 'question', emoji: '❓' },
  { type: 'party', emoji: '🎉' },
] as const;

type Kind = (typeof reactions)[number]['type'];
type State = { counts: Record<Kind, number>; mine: string[] };

export function Reactions({ noteId }: { noteId: string }) {
  const [state, setState] = useState<State | null>(null);

  const refresh = useCallback(() => {
    api<State>('GET', `/notes/${noteId}/reactions`).then(setState).catch(() => undefined);
  }, [noteId]);

  useEffect(() => {
    refresh();
    return realtime.listen((m) => {
      if (m.channel === `note:${noteId}` && m.type === 'note.social' && m.data?.kind === 'reactions') refresh();
    });
  }, [noteId, refresh]);

  const toggle = async (type: Kind) => setState(await api<State>('PUT', `/notes/${noteId}/reactions/${type}`));

  return (
    <section className="note-reactions" aria-label="Reacciones">
      <h2>Reacciones</h2>
      {reactions.map(({ type, emoji }) => (
        <button type="button" key={type} aria-pressed={state?.mine.includes(type) ?? false} onClick={() => void toggle(type)}>
          {emoji} {state?.counts[type] ?? 0}
        </button>
      ))}
    </section>
  );
}
