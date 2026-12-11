<p align="center">
  <img src="docs/marca/streamnote.png" alt="StreamNote" width="760">
</p>

Apuntes modulares, comunidades con permisos y clases en vivo donde los participantes comparten módulos de sus notas entre sí. Corre completa en tu computadora con Docker y en AWS con Terraform y GitHub Actions, con el mismo código.

## Arquitectura en AWS

![Diagrama de arquitectura de StreamNote en AWS](docs/arquitectura/diagrama.png)

Es el diseño completo. Para editar el diagrama, abre `docs/arquitectura/diagrama.excalidraw` en [excalidraw.com](https://excalidraw.com) (menú → Abrir).

## Arrancar en local

Necesitas Docker Desktop (o Docker Engine con Compose v2.20 o superior) y Chrome, Edge o Firefox.

```bash
docker compose up --build
```

La primera vez tarda unos minutos porque descarga imágenes y Terraform crea los recursos. Cuando veas `worker listo`, abre http://localhost:5173.

Para probar los dos roles a la vez, entra con un correo en una ventana normal y con otro en una ventana de incógnito. No se pide contraseña: es un inicio de sesión de desarrollo que en AWS reemplaza Cognito.

### Recorrido de prueba

1. Ana crea una comunidad privada y copia el código de invitación.
2. Beto se une con el código, entra a la comunidad y pulsa "Pedir permiso para transmitir".
3. Ana recibe el aviso, va a Miembros y le activa "Puede transmitir".
4. Ana inicia un directo y pulsa "Compartir cámara". Beto recibe el aviso "está en vivo" y entra.
5. Los dos toman apuntes en su propia nota de la sesión. Ana pasa el cursor sobre un módulo y pulsa "Compartir en el directo"; a Beto le aparece en "Lo que se comparte" y lo agrega a su nota, marcado con resaltador y el nombre de Ana.
6. Ana termina el directo. En un minuto la grabación aparece en la comunidad como provisional. Beto puede "Pedir que se conserve"; Ana pulsa "Conservar".
7. En "Mis notas", cada uno ordena sus notas en carpetas (panel "Mis archivos") y las abre como pestañas sobre la hoja. La nota del directo quedó sola en "Directos / [comunidad]", donde los miembros la ven en solo lectura; se puede mover a una carpeta propia (sigue vinculada, con la etiqueta "de [comunidad]") o desligar: la nota queda solo para su autor y la comunidad se queda con una copia congelada.

## Qué reemplaza a qué

| En AWS | En local | Qué cambia en el código |
| --- | --- | --- |
| Aurora PostgreSQL Serverless v2 + RDS Data API | PostgreSQL 16 | `DB_DRIVER=pg` o `data-api` ([db.ts](backend/src/core/db.ts)) |
| API Gateway HTTP + Lambda | Fastify | Nada: las mismas rutas ([router.ts](backend/src/app/router.ts)) |
| Consumidores SQS en Lambda | Proceso `worker` | Nada: las mismas funciones ([lambda.ts](backend/src/entrypoints/lambda.ts)) |
| SQS, EventBridge, S3, DynamoDB | moto (emulador de AWS) | Solo `AWS_ENDPOINT_URL` |
| EventBridge Scheduler | El worker revisa la tabla cada 10 s | `SCHEDULER_MODE=poll` o `eventbridge` |
| Cognito con Google | `/auth/dev-login` | `AUTH_MODE=local` o `cognito` |
| Amazon IVS + grabación a S3 | MediaMTX (WebRTC WHIP/WHEP) + ffmpeg | `MEDIA_PROVIDER=mediamtx` o `ivs` |
| IVS Chat y Web Push | WebSocket de la API | Interfaz `Realtime` |
| Ciclo de vida de S3 | El worker borra lo provisional vencido | `EMULATE_S3_LIFECYCLE` |

Los recursos de mensajería, almacenamiento y notificaciones los crea Terraform con los mismos módulos en los dos entornos: `infra/terraform/envs/local` apunta a moto e `infra/terraform/envs/aws` a AWS.

## Cómo está armado

```
backend/
  migrations/        SQL del esquema (PostgreSQL / Aurora)
  src/core/          adaptadores: base de datos, colas, eventos, S3, DynamoDB, video, tiempo real
  src/domains/       reglas de negocio: comunidades y permisos, notas y carpetas, directos, notificaciones
  src/entrypoints/   server (API local), worker, lambda (AWS), migrate, bootstrap-local
  scripts/smoke.ts   73 comprobaciones de la API
web/                 React + Vite
infra/
  mediamtx/          configuración del servidor de video local
  terraform/modules  messaging, storage, notifications, database, api
  terraform/envs     local (moto) y aws
e2e/                 prueba con dos navegadores y cámara simulada
```

Decisiones que vienen del documento de arquitectura:

- Autoguardado por cola. `PUT /notes/:id` valida, deja la nota en SQS y responde 202 al instante. El consumidor la aplica solo si su versión es mayor que la guardada, así una escritura vieja que llega tarde no pisa a una nueva. Cada escritura lleva un `opId` para que un mensaje repetido no se aplique dos veces.
- Eventos de dominio. Cada dominio publica en EventBridge (`MemberJoined`, `StreamStarted`, `RecordingReady`…); una regla los lleva a una cola y un consumidor decide a quién avisar.
- Permiso para transmitir. Lo otorga el creador de la comunidad o un moderador; un miembro puede pedirlo.
- Tokens de video. La API firma un token por directo y por acción (emitir o ver), como el token de reproducción de IVS. El servidor de video lo valida en cada conexión.
- Grabaciones provisionales. Todo directo se graba, se une en un MP4 con una copia en audio y se sube a S3 con la etiqueta `estado=provisional`. Si quien transmitió o un moderador no la conserva, se borra al vencer el plazo; si la conserva, la etiqueta pasa a `conservada` y el ciclo de vida la baja a Glacier con el tiempo.

## Pruebas

Sin Docker, sin la app corriendo y sin `npm install`:

```bash
cd web && npm test                                                           # acomodo de la cuadrícula, árbol de archivos y pestañas
```

Con la app corriendo:

```bash
cd backend && npm install && npm run smoke                                   # API: permisos, colas, eventos, tokens
cd e2e && npm install && npx playwright install chromium && npm test         # navegador: directo, módulos, grabación
```

## Problemas comunes

- El directo se queda en "Conectando…". WebRTC necesita el puerto UDP 8189 libre. En Docker Desktop, MediaMTX anuncia `127.0.0.1`, así que el navegador debe estar en la misma computadora.
- Terraform falla al crear los recursos (por ejemplo, sin acceso al registro de Terraform). Usa la alternativa con el SDK de AWS: `COMPOSE_PROFILES=sdk docker compose up`.
- Desaparecieron las grabaciones después de reiniciar el contenedor `aws`. moto guarda todo en memoria; al volver a levantarlo, Terraform recrea los recursos pero vacíos.
- La grabación sale sin video. El grabador guarda MP4, que admite H.264 y VP9 pero no VP8. La app pide uno de esos dos; si tu navegador no ofrece ninguno, se graba solo el audio.

## Desarrollo sin Docker

Necesitas Node 22.18 o superior (en la rama 23, la 23.6 o superior), PostgreSQL 16, `pip install "moto[server]"` y el binario de [MediaMTX](https://github.com/bluenviron/mediamtx/releases).

```bash
moto_server -p 5000 &
AWS_ENDPOINT_URL=http://localhost:5000 npm --prefix backend run bootstrap:local
npm --prefix backend run migrate
# en infra/mediamtx/mediamtx.yml cambia api:4000 por localhost:4000 y /recordings por una carpeta local
mediamtx infra/mediamtx/mediamtx.yml &
AWS_ENDPOINT_URL=http://localhost:5000 MEDIA_RECORDINGS_DIR=<esa carpeta> npm --prefix backend run dev:api
AWS_ENDPOINT_URL=http://localhost:5000 MEDIA_RECORDINGS_DIR=<esa carpeta> npm --prefix backend run dev:worker
npm --prefix web run dev
```

## Desplegar en AWS

Todo se despliega desde GitHub Actions; nadie aplica Terraform a mano salvo el bootstrap.

1. Bootstrap (una vez, y cuando cambian permisos): `infra/bootstrap` crea el bucket del estado, el proveedor OIDC de GitHub y un rol por ambiente con permisos mínimos. Lo aplica una persona con permisos de administrador.
2. PR a `development`: el workflow `plan` corre los tests, Checkov y una regla por cada RNF que se fija en el código (`policies/checkov/rnf.py`); si alguna falla, el PR no se puede aceptar. Infracost comenta el costo.
3. Merge: `deploy` aplica Terraform después de las reglas de OPA (`policies/streamnote.rego`), corre las migraciones por la Data API y sube la web. A `development` va a dev y a `qa` va a qa sin intervención; a `main` va a prod después de la aprobación de un integrante (environment prod).
4. Drift: cada mañana `drift` compara AWS con el código de cada ambiente con un rol de solo lectura y avisa por correo si algo cambió.
5. Destroy: `destroy` (a mano, escribiendo "destruir") borra un ambiente para que no cobre.

### Variables y secretos

No hay llaves de AWS guardadas en ningún lado: GitHub entra con OIDC y asume el rol de cada ambiente. Lo único que hay que cargar es esto.

Bootstrap (en tu terminal, antes de `terraform plan` en `infra/bootstrap`):

| Variable | Para qué | Ejemplo |
|---|---|---|
| `TF_VAR_correos_alertas` | Correos que reciben las alertas de presupuesto | `'["equipo@ejemplo.com","otro@ejemplo.com"]'` |

GitHub, secretos de cada environment (`dev`, `prod` y `drift`):

| Secreto | Para qué | Ejemplo |
|---|---|---|
| `AWS_ROLE_ARN` | Rol que asume el workflow (salida `role_arns` del bootstrap; `drift` usa `drift_role_arn`) | `arn:aws:iam::123456789012:role/lab09-github-actions-dev` |
| `TF_STATE_BUCKET` | Bucket del estado de Terraform (salida `state_bucket`) | `streamnote-tfstate-123456789012` |
| `ALERT_EMAIL` | Correo que recibe las alarmas de CloudWatch | `equipo@ejemplo.com` |

GitHub, secretos del repositorio:

| Secreto | Para qué | Cómo se obtiene |
|---|---|---|
| `VAPID_PUBLIC_KEY` y `VAPID_PRIVATE_KEY` | Firmar los avisos Web Push | `npx web-push generate-vapid-keys` |
| `INFRACOST_CLI_AUTHENTICATION_TOKEN` | Estimar el costo en cada PR | `infracost auth login` y luego `infracost configure get api_key` |

GitHub, variables del repositorio:

| Variable | Para qué | Ejemplo |
|---|---|---|
| `AWS_REGION` | Región de todo el proyecto | `us-east-1` |
| `DOMINIO` | Opcional: dominio propio comprado en Route 53. Vacío = el link de CloudFront | `streamnote.click` |

Se cargan sin que el valor quede en el historial de la terminal:

```bash
gh secret set AWS_ROLE_ARN --env dev        # pide el valor
gh secret set VAPID_PRIVATE_KEY             # del repositorio
gh variable set AWS_REGION --body us-east-1
```

En local no hace falta nada de esto: `docker compose` trae valores para todo. Si quieres cambiar alguno, copia `.env.example` como `.env`.

## Monitoreo

El dashboard de CloudWatch de cada ambiente (salida `dashboard_url`) muestra el uso de endpoints, métodos, códigos de estado, IPs y latencia por ruta a partir de los logs de acceso de la API, la disponibilidad medida, la espera de las colas, el tiempo hasta que una grabación está lista y las métricas de Lambda, Aurora, DynamoDB, CloudFront, WAF e IVS. Las mismas consultas quedan guardadas en Logs Insights. Las alarmas avisan por correo (SNS).

Pruebas de carga con [k6](https://k6.io), siempre contra dev:

| Script | Qué mide |
|---|---|
| `e2e/carga.js` | Lecturas de la web, 30 usuarios (RNF-12) |
| `e2e/carga-escritura.js` | Crear y guardar notas y recordatorios, p95 < 2 s por ruta (RNF-03) |
| `e2e/capacidad.js` | 1 400 usuarios a la vez durante 8 minutos (RNF-09) |
| `e2e/capacidad-escritura.js` | 1 400 usuarios creando y guardando notas, p95 < 2 s (RNF-03 y RNF-09) |

Las pruebas administrativas llaman directo a API Gateway: necesitan la salida `api_url`, el token de la sesión web y el secreto de origen. La web normal usa `/api` detrás de CloudFront y no conoce ese secreto.

```bash
read -rsp "Token: " TOKEN && export TOKEN
export ORIGEN=$(aws lambda get-function-configuration --function-name streamnote-dev-notas --query Environment.Variables.ORIGEN_SECRETO --output text)
docker run --rm -i -e API_URL=<api_url> -e TOKEN -e ORIGEN grafana/k6:0.54.0 run - < e2e/carga.js
```

En PowerShell, copia el token desde la consola del navegador con `copy(JSON.parse(localStorage['streamnote.session']).token)` y luego usa:

```powershell
$env:TOKEN = (Get-Clipboard -Raw).Trim()
$env:ORIGEN = aws lambda get-function-configuration --function-name streamnote-dev-notas --query Environment.Variables.ORIGEN_SECRETO --output text
$env:TOKEN.Substring(0, 3) # debe mostrar eyJ
docker run --rm -i -e API_URL -e TOKEN -e ORIGEN -v "${PWD}:/work" grafana/k6:0.54.0 run /work/e2e/carga.js
```
