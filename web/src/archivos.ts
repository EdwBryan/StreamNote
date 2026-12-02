import { api } from './api';

export async function subirImagen(noteId: string, file: File) {
  const { fileId, uploadUrl } = await api<{ fileId: string; uploadUrl: string }>('POST', `/notes/${noteId}/files`, { name: file.name, type: file.type, size: file.size });
  const response = await fetch(uploadUrl, { method: 'PUT', body: file, headers: { 'content-type': file.type, 'content-length': String(file.size) } });
  if (!response.ok) throw new Error('No se pudo subir la imagen');
  return fileId;
}
