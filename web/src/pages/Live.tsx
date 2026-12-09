import { useEffect, useRef, useState, type FormEvent } from 'react';
import { Link, useParams } from 'react-router-dom';
import { api, realtime, type NoteModule } from '../api';
import { useSession } from '../App';
import { NoteEditor, ModuleView, type NoteEditorHandle } from '../components/NoteEditor';
import { play, publish } from '../webrtc';
import { ivsPlayer, useIvsChat, type ChatMsg } from '../ivs';

interface StreamInfo {
  id: string;
  title: string;
  status: 'live' | 'ended';
  community: { id: string; name: string };
  host: { id: string; name: string };
  isHost: boolean;
  canManage: boolean;
  viewers: number;
  publishing: boolean;
  // Local: el navegador emite por WebRTC. AWS: OBS emite por RTMPS a Amazon IVS
  publish: { kind: 'webrtc'; url: string } | { kind: 'rtmps'; server: string; streamKey: string } | null;
  playback: { kind: 'webrtc'; webrtc: string; hls: string } | { kind: 'ivs'; url: string } | null;
  chat: 'relay' | 'ivs';
}
interface Shared {
  id: string;
  type: NoteModule['type'];
  content: any;
  sourceModuleId?: string | null;
  sharedBy: { id: string; name: string };
  sharedAt: string;
}
export function LivePage() {
  const { id } = useParams();
  const { user } = useSession();
  const [info, setInfo] = useState<StreamInfo | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [noteId, setNoteId] = useState<string | null>(null);
  const [shared, setShared] = useState<Shared[]>([]);
  const [added, setAdded] = useState<Set<string>>(new Set());
  const [chat, setChat] = useState<ChatMsg[]>([]);
  const [ended, setEnded] = useState(false);
  const editor = useRef<NoteEditorHandle>(null);
  const loadShared = () => api<Shared[]>('GET', `/streams/${id}/modules`).then(setShared).catch(() => undefined);
  const ivsChat = useIvsChat(id!, info?.chat === 'ivs' && !ended, (name) => {
    if (name === 'module_shared') loadShared();
    if (name === 'stream_ended') setEnded(true);
  });

  useEffect(() => {
    let alive = true;
    const load = () =>
      api<StreamInfo>('GET', `/streams/${id}`)
        .then((s) => {
          if (!alive) return;
          setInfo((prev) => (prev && prev.status === s.status ? { ...prev, viewers: s.viewers, publishing: s.publishing } : s));
          if (s.status === 'ended') setEnded(true);
        })
        .catch((e) => alive && setError(e.message));
    load();
    const t = setInterval(load, 10000);
    api<Shared[]>('GET', `/streams/${id}/modules`).then((l) => alive && setShared(l)).catch(() => undefined);
    const unsub = realtime.subscribe(`stream:${id}`);
    const unlisten = realtime.listen((m) => {
      if (m.channel !== `stream:${id}`) return;
      if (m.type === 'module.shared') setShared((l) => (l.some((x) => x.id === m.data.id) ? l : [...l, m.data]));
      if (m.type === 'chat.message') setChat((l) => (l.some((x) => x.id === m.data.id) ? l : [...l.slice(-199), m.data]));
      if (m.type === 'stream.ended') setEnded(true);
    });
    return () => {
      alive = false;
      clearInterval(t);
      unsub();
      unlisten();
    };
  }, [id]);

  // Cada participante toma sus apuntes en una nota propia ligada al directo
  useEffect(() => {
    if (!info) return;
    let alive = true;
    (async () => {
      const mine = await api<{ id: string; stream_id: string | null }[]>('GET', '/notes');
      const existing = mine.find((n) => n.stream_id === info.id);
      if (existing) return alive && setNoteId(existing.id);
      if (!alive || info.status !== 'live') return;
      const n = await api('POST', '/notes', { title: info.title, streamId: info.id });
      if (alive) setNoteId(n.id);
    })().catch(() => undefined);
    return () => {
      alive = false;
    };
  }, [info?.id]);

  if (error) return <div className="page"><p className="error">{error}</p></div>;
  if (!info) return <div className="page muted">Entrando al directo…</div>;

  const shareModule = async (m: NoteModule) => {
    await api('POST', `/streams/${info.id}/modules`, { type: m.type, content: m.content, sourceModuleId: m.sourceModuleId ?? m.id });
  };

  const addToNote = (s: Shared) => {
    editor.current?.addModule({ type: s.type, content: s.content, sourceModuleId: s.sourceModuleId ?? s.id, sourceAuthor: s.sharedBy.name });
    setAdded((a) => new Set(a).add(s.id));
  };

  return (
    <div className="live">
      <header className="live-head">
        <div>
          <h1>{info.title}</h1>
          <p className="muted">
            <Link to={`/c/${info.community.id}`}>{info.community.name}</Link>, transmite {info.isHost ? 'tú' : info.host.name}
          </p>
        </div>
        <div className="live-status">
          {ended ? <span className="ended-pill">Terminado</span> : <span className="live-pill">En vivo</span>}
          {!ended && <span className="muted">{info.viewers} {info.viewers === 1 ? 'espectador' : 'espectadores'}</span>}
        </div>
      </header>

      <div className="live-grid">
        <div className="live-left">
          {info.isHost && info.publish?.kind === 'rtmps' ? (
            <ObsStage info={info} ended={ended} onEnded={() => setEnded(true)} />
          ) : info.isHost ? (
            <HostStage info={info} ended={ended} onEnded={() => setEnded(true)} />
          ) : info.playback?.kind === 'ivs' ? (
            <IvsStage info={info} ended={ended} waiting={`Esperando a que ${info.host.name} empiece a transmitir…`} />
          ) : (
            <ViewerStage info={info} ended={ended} />
          )}
          {info.chat === 'ivs' ? (
            <Chat messages={ivsChat.messages} meId={user!.id} disabled={ended} onSend={async (t) => ivsChat.send(t)} />
          ) : (
            <Chat messages={chat} meId={user!.id} disabled={ended} onSend={(t) => api('POST', `/streams/${info.id}/chat`, { text: t }).then(() => true, () => false)} />
          )}
        </div>

        <div className="live-note">
          <p className="muted small">Tus apuntes: solo tú los ves. Para pasarle algo a todos, usa «Compartir en el directo» en un módulo.</p>
          {noteId ? (
            <NoteEditor ref={editor} noteId={noteId} onShare={ended ? undefined : shareModule} compact />
          ) : (
            <p className="muted">{ended ? 'No tomaste apuntes en este directo.' : 'Preparando tu nota…'}</p>
          )}
        </div>

        <aside className="live-shared" aria-label="Módulos compartidos">
          <h2>Lo que se comparte</h2>
          {shared.length === 0 && <p className="muted small">Cuando alguien comparta un módulo de sus apuntes, aparecerá aquí y podrás agregarlo a tu nota.</p>}
          <ol className="shared-list">
            {shared.map((s) => (
              <li key={s.id} className="shared-item">
                <span className="highlight-tag">{s.sharedBy.id === user!.id ? 'Tú' : s.sharedBy.name}</span>
                <ModuleView m={s} />
                {s.sharedBy.id !== user!.id && noteId && (
                  <button type="button" onClick={() => addToNote(s)} disabled={added.has(s.id)}>
                    {added.has(s.id) ? 'Agregado a tu nota' : 'Agregar a mi nota'}
                  </button>
                )}
              </li>
            ))}
          </ol>
        </aside>
      </div>
    </div>
  );
}

function HostStage({ info, ended, onEnded }: { info: StreamInfo; ended: boolean; onEnded: () => void }) {
  const video = useRef<HTMLVideoElement>(null);
  const pc = useRef<RTCPeerConnection | null>(null);
  const media = useRef<MediaStream | null>(null);
  const [state, setState] = useState<'idle' | 'connecting' | 'live' | 'reconnecting' | 'error'>('idle');
  const [message, setMessage] = useState<string | null>(null);
  const stopping = useRef(false);

  const connect = async (attempt = 0): Promise<void> => {
    if (!media.current || stopping.current) return;
    try {
      if (info.publish?.kind !== 'webrtc') return;
      const conn = await publish(info.publish.url, media.current);
      pc.current = conn;
      setState('live');
      conn.onconnectionstatechange = () => {
        if (['failed', 'disconnected'].includes(conn.connectionState) && !stopping.current) {
          conn.close();
          setState('reconnecting');
          // RNF-16: reintentar durante la ventana de reconexión
          setTimeout(() => connect(0), 2000);
        }
      };
    } catch (e) {
      if (attempt < 20 && !stopping.current) {
        setState('reconnecting');
        setTimeout(() => connect(attempt + 1), 3000);
      } else {
        setState('error');
        setMessage((e as Error).message);
      }
    }
  };

  const start = async (kind: 'camera' | 'screen') => {
    setMessage(null);
    setState('connecting');
    try {
      let stream: MediaStream;
      if (kind === 'camera') stream = await navigator.mediaDevices.getUserMedia({ video: { width: 854, height: 480 }, audio: true });
      else {
        stream = await navigator.mediaDevices.getDisplayMedia({ video: { height: 720 }, audio: false });
        const mic = await navigator.mediaDevices.getUserMedia({ audio: true }).catch(() => null);
        mic?.getAudioTracks().forEach((t) => stream.addTrack(t));
      }
      media.current = stream;
      if (video.current) video.current.srcObject = stream;
      await connect();
    } catch (e) {
      setState('error');
      setMessage((e as Error).name === 'NotAllowedError' ? 'No diste permiso para usar la cámara o la pantalla.' : (e as Error).message);
    }
  };

  const stopMedia = () => {
    stopping.current = true;
    pc.current?.close();
    media.current?.getTracks().forEach((t) => t.stop());
  };

  const end = async () => {
    stopMedia();
    await api('POST', `/streams/${info.id}/end`);
    onEnded();
  };

  // En modo estricto React monta, desmonta y vuelve a montar: se reinicia la bandera al montar
  useEffect(() => {
    stopping.current = false;
    return () => stopMedia();
  }, []);
  useEffect(() => {
    if (ended) stopMedia();
  }, [ended]);

  return (
    <div className="stage">
      <video ref={video} autoPlay muted playsInline className={state === 'idle' ? 'hidden' : ''} />
      {state === 'idle' && !ended && (
        <div className="stage-empty">
          <p>Elige qué transmitir. Todos los miembros recibirán un aviso.</p>
          <div className="row-actions">
            <button type="button" className="primary" onClick={() => start('camera')}>Compartir cámara</button>
            <button type="button" onClick={() => start('screen')}>Compartir pantalla</button>
          </div>
        </div>
      )}
      {ended && <div className="stage-empty"><p>El directo terminó. La grabación aparecerá en la comunidad en unos minutos.</p></div>}
      {!ended && (
        <div className="stage-bar">
          <span className={`stage-state ${state}`}>
            {{ idle: 'Sin emitir', connecting: 'Conectando…', live: 'Emitiendo', reconnecting: 'Reconectando…', error: 'Error' }[state]}
          </span>
          {message && <span className="error small">{message}</span>}
          <button type="button" className="danger" onClick={end}>Terminar directo</button>
        </div>
      )}
    </div>
  );
}

function ViewerStage({ info, ended }: { info: StreamInfo; ended: boolean }) {
  const video = useRef<HTMLVideoElement>(null);
  const [state, setState] = useState<'waiting' | 'playing' | 'reconnecting'>('waiting');
  const [muted, setMuted] = useState(true);

  useEffect(() => {
    if (ended || info.playback?.kind !== 'webrtc') return;
    const url = info.playback.webrtc;
    let pc: RTCPeerConnection | null = null;
    let timer: number | undefined;
    let watchdog: number | undefined;
    let alive = true;

    const retry = (ms: number) => {
      clearInterval(watchdog);
      pc?.close();
      pc = null;
      if (alive) timer = window.setTimeout(attempt, ms);
    };

    // Si el video no avanza (sin imagen o congelado), se vuelve a conectar
    const watch = () => {
      let last = -1;
      let stalls = 0;
      watchdog = window.setInterval(() => {
        const v = video.current;
        if (!v) return;
        const advancing = v.videoWidth >= 16 && v.currentTime > last;
        last = v.currentTime;
        stalls = advancing ? 0 : stalls + 1;
        if (stalls >= 3) {
          setState('reconnecting');
          retry(500);
        }
      }, 2000);
    };

    const attempt = async () => {
      try {
        const conn = await play(url, (s) => {
          if (video.current) video.current.srcObject = s;
        });
        if (!alive) return conn.close();
        pc = conn;
        setState('playing');
        watch();
        conn.onconnectionstatechange = () => {
          if (['failed', 'disconnected'].includes(conn.connectionState) && alive && pc === conn) {
            setState('reconnecting');
            retry(2000);
          }
        };
      } catch {
        retry(3000);
      }
    };
    attempt();
    return () => {
      alive = false;
      clearTimeout(timer);
      clearInterval(watchdog);
      pc?.close();
    };
  }, [info.playback, ended]);

  return (
    <div className="stage">
      <video ref={video} autoPlay playsInline muted={muted} className={state === 'playing' && !ended ? '' : 'hidden'} />
      {ended ? (
        <div className="stage-empty"><p>El directo terminó.</p></div>
      ) : state !== 'playing' ? (
        <div className="stage-empty">
          <p>{state === 'waiting' ? `Esperando a que ${info.host.name} empiece a transmitir…` : 'Se cortó la señal. Reconectando…'}</p>
        </div>
      ) : (
        <div className="stage-bar">
          <span className="stage-state live">Viendo en directo</span>
          <button type="button" onClick={() => setMuted(!muted)}>{muted ? 'Activar sonido' : 'Silenciar'}</button>
        </div>
      )}
    </div>
  );
}

// Amazon IVS: si se corta la señal, se vuelve a pedir con un token nuevo hasta que vuelva (RNF-16)
function IvsStage({ info, ended, waiting }: { info: StreamInfo; ended: boolean; waiting: string }) {
  const video = useRef<HTMLVideoElement>(null);
  const player = useRef<Awaited<ReturnType<typeof ivsPlayer>>['player'] | null>(null);
  const [state, setState] = useState<'waiting' | 'playing' | 'reconnecting'>('waiting');
  const [muted, setMuted] = useState(true);

  useEffect(() => {
    if (ended || !video.current) return;
    let alive = true;
    let timer: number | undefined;
    let played = false;
    const reload = async () => {
      try {
        const s = await api<StreamInfo>('GET', `/streams/${info.id}`);
        if (alive && s.status === 'live' && s.playback?.kind === 'ivs') {
          player.current?.load(s.playback.url);
          player.current?.play();
        }
      } catch {
        if (alive) timer = window.setTimeout(reload, 3000);
      }
    };
    const lost = () => {
      setState(played ? 'reconnecting' : 'waiting');
      clearTimeout(timer);
      if (alive) timer = window.setTimeout(reload, 3000);
    };
    ivsPlayer(video.current)
      .then(({ player: p, PlayerState, PlayerEventType }) => {
        if (!alive) return p.delete();
        player.current = p;
        p.setMuted(true);
        p.addEventListener(PlayerState.PLAYING, () => {
          played = true;
          setState('playing');
        });
        p.addEventListener(PlayerState.ENDED, lost);
        p.addEventListener(PlayerEventType.ERROR, lost);
        reload();
      })
      .catch(() => setState('waiting'));
    return () => {
      alive = false;
      clearTimeout(timer);
      player.current?.delete();
      player.current = null;
    };
  }, [info.id, ended]);

  useEffect(() => player.current?.setMuted(muted), [muted]);

  return (
    <div className="stage">
      <video ref={video} playsInline className={state === 'playing' && !ended ? '' : 'hidden'} />
      {ended ? (
        <div className="stage-empty"><p>El directo terminó.</p></div>
      ) : state !== 'playing' ? (
        <div className="stage-empty">
          <p>{state === 'waiting' ? waiting : 'Se cortó la señal. Reconectando…'}</p>
        </div>
      ) : (
        <div className="stage-bar">
          <span className="stage-state live">En directo</span>
          <button type="button" onClick={() => setMuted(!muted)}>{muted ? 'Activar sonido' : 'Silenciar'}</button>
        </div>
      )}
    </div>
  );
}

// El anfitrión emite con OBS: se le muestran el servidor y su clave, que no cambian entre directos
function ObsStage({ info, ended, onEnded }: { info: StreamInfo; ended: boolean; onEnded: () => void }) {
  const [showKey, setShowKey] = useState(false);
  if (info.publish?.kind !== 'rtmps') return null;
  const { server, streamKey } = info.publish;
  const end = async () => {
    await api('POST', `/streams/${info.id}/end`);
    onEnded();
  };
  return (
    <>
      <IvsStage info={info} ended={ended} waiting="Esperando la señal de OBS…" />
      {ended ? (
        <p className="muted small">Detén también la transmisión en OBS. La grabación aparecerá en la comunidad en unos minutos.</p>
      ) : (
        <div className="obs">
          <p className="small">En OBS: Ajustes → Emisión → Servicio «Personalizado». Pega estos datos y pulsa «Iniciar transmisión».</p>
          <div className="obs-field">
            <span>Servidor</span>
            <code>{server}</code>
            <button type="button" onClick={() => navigator.clipboard.writeText(server)}>Copiar</button>
          </div>
          <div className="obs-field">
            <span>Clave de retransmisión</span>
            <code>{showKey ? streamKey : '••••••••••••'}</code>
            <button type="button" onClick={() => setShowKey(!showKey)}>{showKey ? 'Ocultar' : 'Mostrar'}</button>
            <button type="button" onClick={() => navigator.clipboard.writeText(streamKey)}>Copiar</button>
          </div>
          <p className="muted small">La clave es tuya y sirve para todos tus directos: no la compartas.</p>
          <button type="button" className="danger" onClick={end}>Terminar directo</button>
        </div>
      )}
    </>
  );
}

function Chat({ messages, meId, disabled, onSend }: { messages: ChatMsg[]; meId: string; disabled: boolean; onSend: (text: string) => Promise<boolean> }) {
  const [text, setText] = useState('');
  const list = useRef<HTMLOListElement>(null);
  useEffect(() => {
    list.current?.scrollTo({ top: list.current.scrollHeight });
  }, [messages.length]);
  const send = async (e: FormEvent) => {
    e.preventDefault();
    if (!text.trim()) return;
    const t = text;
    setText('');
    if (!(await onSend(t))) setText(t);
  };
  return (
    <section className="chat" aria-label="Chat">
      <ol ref={list}>
        {messages.length === 0 && <li className="muted small">Los mensajes del chat no se guardan.</li>}
        {messages.map((m) => (
          <li key={m.id} className={m.from.id === meId ? 'mine' : ''}>
            <strong>{m.from.id === meId ? 'Tú' : m.from.name}</strong> {m.text}
          </li>
        ))}
      </ol>
      <form onSubmit={send}>
        <input value={text} onChange={(e) => setText(e.target.value)} placeholder={disabled ? 'El directo terminó' : 'Escribe al grupo'} disabled={disabled} maxLength={500} aria-label="Mensaje" />
        <button disabled={disabled}>Enviar</button>
      </form>
    </section>
  );
}
