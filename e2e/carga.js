// Prueba de carga de la API con k6: sube a 30 usuarios a la vez y mide latencia y errores.
// El token y el secreto de origen van por variable de entorno y nunca se guardan.
//   API_URL=https://... TOKEN=... ORIGEN=... k6 run e2e/carga.js
import http from 'k6/http';
import { check, sleep } from 'k6';

const API = __ENV.API_URL;
const headers = { Authorization: `Bearer ${__ENV.TOKEN}`, 'x-origen-cloudfront': __ENV.ORIGEN };

export const options = {
  stages: [
    { duration: '30s', target: 10 },
    { duration: '1m', target: 30 },
    { duration: '30s', target: 0 },
  ],
  // RNF-12: menos del 2 % de solicitudes con error
  thresholds: {
    http_req_failed: ['rate<0.02'],
    http_req_duration: ['p(95)<1000'],
  },
};

// Lo que pide la web al entrar: perfil, notas, comunidades y avisos
const rutas = ['/me', '/notes', '/communities', '/communities/discover', '/notifications', '/files'];

export default function () {
  for (const ruta of rutas) {
    const res = http.get(`${API}${ruta}`, { headers, tags: { ruta } });
    check(res, { 'responde 200': (r) => r.status === 200 });
  }
  sleep(1);
}
