// Amazon IVS en la web: reproductor de baja latencia, IVS Chat y grabaciones en HLS.
import { useEffect, useRef, useState } from 'react';
import wasmWorker from 'amazon-ivs-player/dist/assets/amazon-ivs-wasmworker.min.js?url';
import wasmBinary from 'amazon-ivs-player/dist/assets/amazon-ivs-wasmworker.min.wasm?url';
import { api } from './api';

export async function ivsPlayer(video: HTMLVideoElement) {
  const ivs = await import('amazon-ivs-player');
  if (!ivs.isPlayerSupported) throw new Error('Este navegador no puede reproducir el directo');
  const player = ivs.create({ wasmWorker, wasmBinary });
  player.attachHTMLVideoElement(video);
  return { player, PlayerState: ivs.PlayerState, PlayerEventType: ivs.PlayerEventType };
}

/** Las grabaciones se sirven por CloudFront en el mismo dominio: basta con dejar las cookies firmadas. */
export function setRecordingCookies(cookies: Record<string, string>) {
  for (const [name, value] of Object.entries(cookies)) document.cookie = `${name}=${value}; path=/ivs/; secure; samesite=strict`;
}

export async function playHls(video: HTMLVideoElement, url: string) {
  if (video.canPlayType('application/vnd.apple.mpegurl')) {
    video.src = url;
    return () => video.removeAttribute('src');
  }
  const { default: Hls } = await import('hls.js');
  const hls = new Hls();
  hls.loadSource(url);
  hls.attachMedia(video);
  return () => hls.destroy();
}

export interface ChatMsg {
  id: string;
  text: string;
  from: { id: string; name: string };
  at: string;
}

interface IvsChatEvent {
  Type: string;
  Id: string;
  Content: string;
  EventName?: string;
  SendTime: string;
  Sender: { UserId: string; Attributes?: { name?: string } };
}

/** Sala de IVS Chat del directo: el navegador se conecta directo con un token de la API. */
export function useIvsChat(streamId: string, enabled: boolean, onEvent?: (name: string) => void) {
  const [messages, setMessages] = useState<ChatMsg[]>([]);
  const socket = useRef<WebSocket | null>(null);
  const eventHandler = useRef(onEvent);
  eventHandler.current = onEvent;

  useEffect(() => {
    if (!enabled) return;
    let alive = true;
    let timer: number | undefined;
    const connect = async () => {
      try {
        const { endpoint, token } = await api<{ endpoint: string; token: string }>('POST', `/streams/${streamId}/chat/token`);
        if (!alive) return;
        const ws = new WebSocket(endpoint, token);
        socket.current = ws;
        ws.onmessage = (e) => {
          const d = JSON.parse(e.data) as IvsChatEvent;
          // Avisos de la API (módulo compartido, fin del directo)
          if (d.Type === 'EVENT' && d.EventName) return eventHandler.current?.(d.EventName);
          if (d.Type !== 'MESSAGE') return;
          const msg = { id: d.Id, text: d.Content, from: { id: d.Sender.UserId, name: d.Sender.Attributes?.name ?? '' }, at: d.SendTime };
          setMessages((l) => (l.some((x) => x.id === msg.id) ? l : [...l.slice(-199), msg]));
        };
        ws.onclose = () => {
          if (alive) timer = window.setTimeout(connect, 3000);
        };
      } catch {
        if (alive) timer = window.setTimeout(connect, 5000);
      }
    };
    connect();
    return () => {
      alive = false;
      clearTimeout(timer);
      socket.current?.close();
    };
  }, [streamId, enabled]);

  const send = (text: string) => {
    const ws = socket.current;
    if (ws?.readyState !== WebSocket.OPEN) return false;
    ws.send(JSON.stringify({ Action: 'SEND_MESSAGE', RequestId: crypto.randomUUID(), Content: text }));
    return true;
  };
  return { messages, send };
}
