# Cómo arrancar PRY-WhaTurnMaker

Guía operativa del proyecto que contiene el asistente de WhatsApp. El proyecto
`PRY-WhaTurnMaker` quedó solo con la documentación.

---

## 1. Requisitos

- Docker y Docker Compose v2.
- Una clave de LLM (OpenRouter en este proyecto).
- Un número de WhatsApp dedicado para pruebas.
- Opcional: dominio y DNS para producción con Caddy.

---

## 2. Arranque rápido

```bash
cd /home/pkar/Proyects/PRY-WhaTurnMaker
./start.sh
```

`start.sh` hace todo esto:

1. Usa una configuración local de Docker si hace falta.
2. Copia `.env.example` a `.env` si no existe.
3. Construye y levanta los contenedores.
4. Espera a Postgres.
5. Ejecuta las migraciones Alembic.
6. Carga el plan base y prompt global.
7. Muestra el estado y `/health`.

Si quieres hacerlo manualmente:

```bash
export DOCKER_CONFIG="$PWD/.docker"
mkdir -p .docker && printf '{"auths":{}}\n' > .docker/config.json

docker compose up -d --build
docker compose exec -T backend alembic upgrade head
docker compose exec -T backend python -m scripts.seed_plans
docker compose ps
```

> Importante: `docker compose restart` **no recarga** cambios de `.env`.
> Después de editar `.env`, usa siempre `docker compose up -d`.

---

## 3. Variables de entorno

Archivo:

```text
/home/pkar/Proyects/PRY-WhaTurnMaker/.env
```

Plantilla:

```text
/home/pkar/Proyects/PRY-WhaTurnMaker/.env.example
```

Variables críticas:

| Variable | Qué hace |
|---|---|
| `POSTGRES_PASSWORD` | Superusuario de Postgres |
| `APP_DB_PASSWORD` | Usuario de la base `app` |
| `EVOLUTION_DB_PASSWORD` | Usuario de la base `evolution` |
| `EVOLUTION_API_KEY` | API key de Evolution |
| `WEBHOOK_SECRET` | Base para derivar el secreto por negocio |
| `ADMIN_TOKEN` | Token de `/admin`; si está vacío usa `WEBHOOK_SECRET` |
| `LLM_API_KEY` | Clave del proveedor LLM |
| `LLM_MODEL` | Modelo por defecto del plan base |
| `LLM_FALLBACK_MODEL` | Modelo de respaldo (apagado por defecto) |
| `BACKUP_ENCRYPTION_KEY` | Clave para cifrar respaldos |
| `DOMAIN_API` / `DOMAIN_EVO` | Dominios de Caddy en producción |

Si cambias `LLM_MODEL`, actualiza el plan base:

```bash
docker compose exec -T backend python -m scripts.seed_plans
```

Si cambias `WEBHOOK_SECRET`, debes volver a configurar el webhook de Evolution
con el nuevo secreto derivado.

---

## 4. Alta de un negocio

```bash
docker compose exec -T backend python -m scripts.create_business \
  --name "Barbería Demo" \
  --phone 573001234567 \
  --instance demo \
  --plan base
```

El script imprime:

- ID del negocio.
- ID del recurso.
- URL del webhook (`/webhook/demo`).
- Secreto derivado del webhook.

Para consultar el secreto de una instancia:

```bash
docker compose exec -T backend python -c \
"from src.config.security import derive_business_secret; print(derive_business_secret('demo'))"
```

---

## 5. Crear/verificar la instancia de Evolution

### 5.1 Ver instancias

```bash
docker compose exec -T backend python - <<'PY'
import json, os, urllib.request
key = os.environ["EVOLUTION_API_KEY"]
req = urllib.request.Request(
    "http://evolution-api:8080/instance/fetchInstances",
    headers={"apikey": key},
)
for item in json.loads(urllib.request.urlopen(req, timeout=10).read()):
    print(item.get("name"), item.get("connectionStatus"), item.get("ownerJid"))
PY
```

### 5.2 Crear la instancia y configurar webhook

```bash
docker compose exec -T backend python - <<'PY'
import json, os, urllib.request

key = os.environ["EVOLUTION_API_KEY"]
secret = __import__("src.config.security", fromlist=["derive_business_secret"]).derive_business_secret("demo")

payload = {
    "instanceName": "demo",
    "qrcode": True,
    "integration": "WHATSAPP-BAILEYS",
}
req = urllib.request.Request(
    "http://evolution-api:8080/instance/create",
    data=json.dumps(payload).encode(),
    headers={"Content-Type": "application/json", "apikey": key},
    method="POST",
)
with urllib.request.urlopen(req, timeout=30) as r:
    print("instancia:", r.status)

webhook = {
    "webhook": {
        "enabled": True,
        "url": "http://backend:3000/webhook/demo",
        "byEvents": False,
        "base64": True,
        "events": ["MESSAGES_UPSERT", "CONNECTION_UPDATE"],
        "headers": {"X-Webhook-Secret": secret},
    }
}
req = urllib.request.Request(
    "http://evolution-api:8080/webhook/set/demo",
    data=json.dumps(webhook).encode(),
    headers={"Content-Type": "application/json", "apikey": key},
    method="POST",
)
with urllib.request.urlopen(req, timeout=30) as r:
    print("webhook:", r.status)
PY
```

---

## 6. Obtener el QR

```bash
cd /home/pkar/Proyects/PRY-WhaTurnMaker
./qr.sh demo
```

El QR queda en:

```text
/home/pkar/Proyects/PRY-WhaTurnMaker/demo-qr.png
```

Ábrelo:

```bash
xdg-open /home/pkar/Proyects/PRY-WhaTurnMaker/demo-qr.png
```

En el teléfono:

```text
WhatsApp → Ajustes → Dispositivos vinculados → Vincular dispositivo
```

El QR caduca en pocos minutos. Si se vence, ejecuta `./qr.sh demo` de nuevo.

Si la instancia ya está vinculada, `./qr.sh demo` responderá que ya está
conectada y no generará un QR nuevo.

Verificar conexión:

```bash
docker compose exec -T backend python - <<'PY'
import json, os, urllib.request
key = os.environ["EVOLUTION_API_KEY"]
req = urllib.request.Request(
    "http://evolution-api:8080/instance/fetchInstances",
    headers={"apikey": key},
)
for item in json.loads(urllib.request.urlopen(req, timeout=10).read()):
    print(item.get("name"), item.get("connectionStatus"), item.get("ownerJid"))
PY
```

Debe aparecer `demo open ...`.

---

## 6.1 Agregar otro número / negocio

Cada número de WhatsApp corresponde a **un negocio + una instancia de
Evolution**. Ejemplo: una segunda sede con número propio e instancia `norte`.

### Paso 1: crear el negocio

```bash
docker compose exec -T backend python -m scripts.create_business \
  --name "Barbería Norte" \
  --phone 573001112233 \
  --instance norte \
  --plan base
```

Reglas:

- `--phone` es el identificador natural del negocio y debe ser único.
- `--instance` será el nombre de la sesión en Evolution y también debe ser
  único. Se usa en la URL `/webhook/norte`.
- El script imprime el secreto derivado del webhook.

### Paso 2: crear y configurar la instancia en Evolution

```bash
docker compose exec -T backend python -m scripts.setup_instance \
  --instance norte
```

Esto:

- Crea la instancia si no existe.
- Configura el webhook hacia `http://backend:3000/webhook/norte`.
- Usa el secreto derivado de `WEBHOOK_SECRET` para esa instancia.
- Muestra el estado actual (`connecting`, `open`, etc.).

### Paso 3: generar el QR

```bash
./qr.sh norte
```

El QR queda en:

```text
/home/pkar/Proyects/PRY-WhaTurnMaker/norte-qr.png
```

### Paso 4: escanear y verificar

En el teléfono de esa sede:

```text
WhatsApp → Ajustes → Dispositivos vinculados → Vincular dispositivo
```

Verificar:

```bash
docker compose exec -T backend python - <<'PY'
import json, os, urllib.request
key = os.environ["EVOLUTION_API_KEY"]
req = urllib.request.Request(
    "http://evolution-api:8080/instance/fetchInstances",
    headers={"apikey": key},
)
for item in json.loads(urllib.request.urlopen(req, timeout=10).read()):
    print(item.get("name"), item.get("connectionStatus"), item.get("ownerJid"))
PY
```

Debe aparecer `norte open ...`.

### Notas importantes

- Si cambias `WEBHOOK_SECRET`, vuelve a ejecutar `setup_instance` para **todas**
  las instancias, porque el secreto derivado cambia.
- Si la instancia ya está conectada, `./qr.sh norte` no generará QR.
- Cada instancia tiene su propio número, sus propios servicios, recursos,
  horarios y clientes; el aislamiento se hace por `business_id`.

---

## 7. Servicios, recursos y horarios

El negocio recién creado tiene un recurso y horario lunes–sábado 9:00–18:00.
Los servicios se crean por el API de administración.

Token de administración:

```text
X-Admin-Token: <ADMIN_TOKEN o WEBHOOK_SECRET>
```

Ejemplo para crear un servicio:

```bash
docker compose exec -T backend python - <<'PY'
import json, urllib.request
business_id = "REEMPLAZA_CON_EL_ID"
payload = {
    "name": "Corte de cabello",
    "duration_min": 30,
    "buffer_min": 5,
    "price": 25000,
    "currency": "COP",
}
req = urllib.request.Request(
    f"http://localhost:3000/admin/businesses/{business_id}/services",
    data=json.dumps(payload).encode(),
    headers={
        "Content-Type": "application/json",
        "X-Admin-Token": "TU_ADMIN_TOKEN_O_WEBHOOK_SECRET",
    },
    method="POST",
)
with urllib.request.urlopen(req, timeout=10) as r:
    print(r.status, r.read().decode())
PY
```

Rutas útiles del admin:

```text
GET/POST  /admin/businesses/{id}/services
GET/POST  /admin/businesses/{id}/resources
GET/POST  /admin/businesses/{id}/rules
GET/POST  /admin/businesses/{id}/exceptions
GET       /admin/businesses/{id}/appointments
GET       /admin/businesses/{id}/metrics
GET/PUT   /admin/businesses/{id}/settings
```

---

## 8. Verificar que todo funciona

```bash
# Estado de contenedores
docker compose ps

# Health
docker compose exec -T backend python -c \
"import urllib.request; print(urllib.request.urlopen('http://localhost:3000/health').read().decode())"

# Logs
docker compose logs -f backend worker evolution-api
```

Prueba real: escribe desde otro teléfono al número vinculado.

```text
Hola, quiero agendar un corte
```

Si el bot no responde, revisa en orden:

1. La instancia está en `open`.
2. `LLM_API_KEY` es válida y tiene saldo.
3. Logs del worker.
4. Que el webhook siga configurado en Evolution.

---

## 9. Comandos del día a día

```bash
# Arrancar
./start.sh

# Detener sin borrar datos
./stop.sh

# Ver logs
docker compose logs -f backend worker

# Reiniciar tras cambiar código (sin tocar .env)
docker compose restart backend worker

# Aplicar cambios de .env (recrea contenedores)
docker compose up -d

# Migraciones
docker compose exec -T backend alembic upgrade head

# QR
./qr.sh demo
```

### Borrar todo y empezar de cero

> Esto elimina la base de datos, la sesión de WhatsApp y los respaldos locales.

```bash
docker compose down -v
./start.sh
```

---

## 10. Producción

1. Cambiar todos los secretos de ejemplo en `.env`.
2. `APP_ENV=production`.
3. Configurar `DOMAIN_API` y `DOMAIN_EVO` + DNS.
4. Levantar Caddy:
   ```bash
   docker compose --profile production up -d
   ```
5. Configurar `BACKUP_ENCRYPTION_KEY` y un volumen persistente para
   `/backups`.
6. Probar restauración de respaldos.
7. Configurar monitoreo externo de `/health`.

Caddy solo publica:

```text
https://$DOMAIN_API/webhook/*
https://$DOMAIN_API/admin/*
https://$DOMAIN_API/health
https://$DOMAIN_API/docs*
https://$DOMAIN_API/openapi.json
https://$DOMAIN_EVO -> evolution-api:8080
```

---

## 11. Estructura del proyecto

```text
PRY-WhaTurnMaker/
├── start.sh                 # arranque completo
├── stop.sh                  # parada sin borrar datos
├── qr.sh                    # genera el QR de una instancia
├── docker-compose.yml
├── Caddyfile
├── .env                     # secretos locales (no se sube a git)
├── .env.example
├── WTM-Back/
│   ├── src/
│   │   ├── main.py          # entrypoint FastAPI
│   │   ├── composition.py   # contenedor de dependencias
│   │   ├── api/             # webhook, admin, health
│   │   ├── workers/         # settings ARQ, jobs y cron
│   │   ├── modules/         # tenancy, catalog, booking, conversations, metering
│   │   ├── integrations/    # channels, consoles, llm, stt
│   │   ├── shared/          # config, db, security, queue, audit, domain
│   │   └── migrations/      # Alembic
│   ├── scripts/
│   ├── tests/
│   ├── Dockerfile
│   └── alembic.ini
├── WTM-Front/
├── WTM-Docs/
│   ├── documentación/       # ARCHITECTURE, DESIGN, PLAN, NEGOCIO, Legal
│   ├── funcionales/         # COMO_ARRANCAR
│   └── diagramas/           # modelo-datos.html
└── WTM-DB/                  # script de inicialización de bases y usuarios
```

---

## 12. Problemas frecuentes

### Docker no puede descargar imágenes

En esta máquina el `credsStore` de Docker Desktop está roto. Los scripts usan
una configuración local:

```text
PRY-WhaTurnMaker/.docker/config.json
```

Si ejecutas `docker compose` manualmente, usa:

```bash
cd /home/pkar/Proyects/PRY-WhaTurnMaker
export DOCKER_CONFIG="$PWD/.docker"
```

### El QR se vence

```bash
./qr.sh demo
```

### El bot no responde

```bash
docker compose logs --tail=100 worker
docker compose exec -T backend python -c \
"from src.config.settings import settings; print(settings.llm_model, bool(settings.llm_api_key))"
```

### Cambié `.env` y no se aplicó

```bash
docker compose up -d
```
