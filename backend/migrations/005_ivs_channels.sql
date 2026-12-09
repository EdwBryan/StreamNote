-- Amazon IVS: un canal y una sala de chat por anfitrión, que reutilizan todos sus directos
CREATE TABLE stream_channels (
  user_id         uuid PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
  channel_arn     text NOT NULL UNIQUE,
  ingest_endpoint text NOT NULL,
  playback_url    text NOT NULL,
  room_arn        text NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE stream_sessions DROP CONSTRAINT stream_sessions_media_path_key;
CREATE INDEX stream_sessions_media_path_idx ON stream_sessions(media_path, started_at DESC);
