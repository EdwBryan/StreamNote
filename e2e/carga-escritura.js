// Prueba de escritura con k6 (RNF-03): crear nota, guardarla tres veces y crear un recordatorio.
// Cada usuario borra lo que creó al terminar. Token y secreto van por variable de entorno.
//   API_URL=https://... TOKEN=... ORIGEN=... k6 run e2e/carga-escritura.js
import http from 'k6/http';
import { check, sleep } from 'k6';
import { uuidv4 } from 'https://jslib.k6.io/k6-utils/1.4.0/index.js';

const API = __ENV.API_URL;
const params = (ruta) => ({ headers: { Authorization: `Bearer ${__ENV.TOKEN}`, 'Content-Type': 'application/json', 'x-origen-cloudfront': __ENV.ORIGEN }, tags: { ruta } });

export const options = {
  stages: [
    { duration: '30s', target: 10 },
    { duration: '1m', target: 30 },
    { duration: '30s', target: 0 },
  ],
  // RNF-03: guardar en menos de 2 s (p95); por ruta, para ver cuál se demora
  thresholds: {
    http_req_failed: ['rate<0.02'],
    'http_req_duration{ruta:crear-nota}': ['p(95)<2000'],
    'http_req_duration{ruta:guardar-nota}': ['p(95)<2000'],
    'http_req_duration{ruta:crear-recordatorio}': ['p(95)<2000'],
  },
};

const ok = (r) => r.status >= 200 && r.status < 300;

export default function () {
  const nota = http.post(`${API}/notes`, JSON.stringify({ title: `Carga ${__VU}-${__ITER}` }), params('crear-nota'));
  if (!check(nota, { 'crea la nota': ok })) return;
  const id = nota.json('id');

  // Guardar como lo hace la web: cada guardado sube la versión y lleva un identificador único
  for (let version = 1; version <= 3; version++) {
    const modulos = [{ id: uuidv4(), type: 'text', content: { text: `Apunte ${version}` } }];
    const r = http.put(`${API}/notes/${id}`, JSON.stringify({ opId: uuidv4(), version, title: `Carga ${__VU}-${__ITER}`, modules: modulos }), params('guardar-nota'));
    check(r, { 'guarda la nota': ok });
    sleep(1);
  }

  const manana = new Date(Date.now() + 24 * 3600 * 1000).toISOString();
  const rec = http.post(`${API}/reminders`, JSON.stringify({ title: 'Repasar', fireAt: manana }), params('crear-recordatorio'));
  check(rec, { 'crea el recordatorio': ok });

  if (ok(rec)) http.del(`${API}/reminders/${rec.json('id')}`, null, params('limpieza'));
  http.del(`${API}/notes/${id}`, null, params('limpieza'));
  sleep(1);
}
