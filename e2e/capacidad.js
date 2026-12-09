// Prueba de capacidad con k6 (RNF-09): 1 400 usuarios conectados a la vez, como en semana de evaluaciones.
// Cada uno abre sus notas, sus avisos y sus comunidades y se queda leyendo unos segundos.
// Correrla en dev, nunca en prod. Token y secreto van por variable de entorno.
//   API_URL=https://... TOKEN=... ORIGEN=... k6 run e2e/capacidad.js
import http from 'k6/http';
import { check, sleep } from 'k6';

const API = __ENV.API_URL;
const headers = { Authorization: `Bearer ${__ENV.TOKEN}`, 'x-origen-cloudfront': __ENV.ORIGEN };

export const options = {
  stages: [
    { duration: '2m', target: 700 },
    { duration: '2m', target: 1400 },
    { duration: '3m', target: 1400 }, // se sostiene el pico
    { duration: '1m', target: 0 },
  ],
  thresholds: {
    http_req_failed: ['rate<0.02'], // RNF-12
    http_req_duration: ['p(95)<2000'], // RNF-03
  },
};

const rutas = ['/notes', '/notifications', '/communities'];

export default function () {
  for (const ruta of rutas) {
    const r = http.get(`${API}${ruta}`, { headers, tags: { ruta } });
    check(r, { 'responde 200': (x) => x.status === 200 });
  }
  sleep(5 + Math.random() * 10); // un usuario real lee entre 5 y 15 s antes de la siguiente acción
}
