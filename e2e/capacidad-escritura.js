// Prueba de capacidad con escrituras (RNF-03 y RNF-09): 1 400 usuarios a la vez tomando apuntes.
// Cada uno abre sus notas, crea una, la guarda tres veces mientras escribe y la borra al terminar.
// Correrla en dev, nunca en prod. Token y secreto van por variable de entorno.
//   API_URL=https://... TOKEN=... ORIGEN=... k6 run e2e/capacidad-escritura.js
import http from 'k6/http';
import { check, sleep } from 'k6';
import { uuidv4 } from 'https://jslib.k6.io/k6-utils/1.4.0/index.js';

const API = __ENV.API_URL;
const params = (ruta) => ({ headers: { Authorization: `Bearer ${__ENV.TOKEN}`, 'Content-Type': 'application/json', 'x-origen-cloudfront': __ENV.ORIGEN }, tags: { ruta } });

export const options = {
  stages: [
    { duration: '2m', target: 700 },
    { duration: '2m', target: 1400 },
    { duration: '3m', target: 1400 }, // se sostiene el pico
    { duration: '1m', target: 0 },
  ],
  thresholds: {
    http_req_failed: ['rate<0.02'], // RNF-12
    'http_req_duration{ruta:crear-nota}': ['p(95)<2000'], // RNF-03
    'http_req_duration{ruta:guardar-nota}': ['p(95)<2000'], // RNF-03
  },
};

const ok = (r) => r.status >= 200 && r.status < 300;

export default function () {
  check(http.get(`${API}/notes`, params('abrir-notas')), { 'abre sus notas': ok });

  const titulo = `Capacidad ${__VU}-${__ITER}`;
  const nota = http.post(`${API}/notes`, JSON.stringify({ title: titulo }), params('crear-nota'));
  if (!check(nota, { 'crea la nota': ok })) {
    sleep(5);
    return;
  }
  const id = nota.json('id');

  for (let version = 1; version <= 3; version++) {
    sleep(5 + Math.random() * 10); // escribe entre 5 y 15 s antes de cada guardado
    const modulos = [{ id: uuidv4(), type: 'text', content: { text: `Apunte ${version}` } }];
    const r = http.put(`${API}/notes/${id}`, JSON.stringify({ opId: uuidv4(), version, title: titulo, modules: modulos }), params('guardar-nota'));
    check(r, { 'guarda la nota': ok });
  }

  http.del(`${API}/notes/${id}`, null, params('limpieza'));
}
