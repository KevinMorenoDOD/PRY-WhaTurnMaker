# Asistente IA para WhatsApp — Gestión de citas (SaaS multi-negocio)

Asistente virtual para **negocios que agendan citas** (barberías, consultorios, estudios, etc.) que atiende por WhatsApp, responde preguntas frecuentes **del negocio** y **agenda, cancela y reagenda citas** usando un LLM con *tool calling*. Un solo despliegue atiende a varios negocios (multi-tenant), cada uno con su propio número, servicios, horarios y estilo.

> **Estado:** documentación y plan de implementación listos. El código de aplicación (`WTM-Back/src`) se construye por fases según [`PLAN.md`](./WTM-Docs/documentación/PLAN.md).
>
> **Etapa actual:** un solo plan (`base`) con WhatsApp por Evolution API y transcripción de audios habilitada para todos los negocios. Sin cobro ni planes de pago.
>
> **Arranque:** ver [`COMO_ARRANCAR.md`](./WTM-Docs/funcionales/COMO_ARRANCAR.md). Comando rápido: `./start.sh`.
> Ver [`ARCHITECTURE.md`](./WTM-Docs/documentación/ARCHITECTURE.md), [`DESIGN.md`](./WTM-Docs/documentación/DESIGN.md), [`PLAN.md`](./WTM-Docs/documentación/PLAN.md), [`NEGOCIO.md`](./WTM-Docs/documentación/NEGOCIO.md) y [`Legal.md`](./WTM-Docs/documentación/Legal.md).

---

## Características

- Conversación natural en WhatsApp con el **estilo del negocio** (ejemplos reales de mensajes del dueño) y retraso de respuesta configurable ("escribiendo…").
- **Alcance acotado al negocio:** no es un asistente de propósito general. Se presenta como asistente virtual y responde con honestidad si le preguntan.
- Agenda con **servicios, recursos (barberos/profesionales) y horarios editables**, excepciones (festivos, vacaciones, bloqueos), reservas provisionales y **prevención de doble reserva en la base de datos**.
- **Recordatorios de cita** desde el MVP.
- **Traspaso a humano** por reglas, por intención (LLM) o cuando el dueño responde: el bot se pausa y avisa por la consola activa (app de WhatsApp, Telegram opcional; Chatwoot previsto).
- **Notas de voz** incluidas: transcripción del audio, que se descarta tras procesarlo.
- **Configuración por tenant en base de datos:** un plan `base` con WhatsApp y audios habilitados; el esquema soporta más planes y complementos sin rediseño.
- Idempotencia de webhooks, debounce de mensajes seguidos, lock por cliente y envío idempotente.
- Registro de consumo del LLM/STT por negocio (`llm_usage`).
- Canal desacoplado: Evolution API hoy; API oficial de WhatsApp (o coexistencia) después.
- Respaldos **por número de recepción**, independientes de la sesión de WhatsApp.

## Stack

| Capa | Tecnología |
|---|---|
| Canal WhatsApp | Evolution API (QR) · API oficial después |
| Backend | Python 3.12 + FastAPI + SQLAlchemy (async) + Alembic |
| Cola | **ARQ** sobre Redis (worker separado) |
| Base de datos | PostgreSQL 16 |
| Redis | Dos instancias: caché de Evolution y cola (AOF, `noeviction`) |
| Proxy / HTTPS | Caddy 2 |
| LLM | OpenRouter en pruebas; proveedor final por definir |
| Consola del dueño | App de WhatsApp · Telegram (opcional) · Chatwoot (módulo listo, no desplegado) |
| Despliegue | Docker Compose (WSL en desarrollo, VPS en producción) |

## Cómo fluye un mensaje

```mermaid
graph LR
    C[Cliente WhatsApp] --> E[Evolution API<br/>1 instancia por negocio]
    E -->|webhook| B[Backend FastAPI]
    B -->|guarda| P[(PostgreSQL)]
    B -->|encola IDs| Q[(Redis + ARQ)]
    Q --> W[Worker]
    W <--> L[LLM]
    W <--> P
    W -->|envía con retraso| E
```

1. El webhook valida, filtra, deduplica y **guarda** el mensaje; encola `process_conversation` con unos segundos de espera (debounce).
2. El worker agrupa los mensajes, arma el contexto (prompt activo, estilo, resumen, historial, servicios, hora local) y llama al LLM con herramientas.
3. Los turnos los **decide el código** (módulo `booking`): huecos, reserva provisional, confirmación y restricción en Postgres.
4. La respuesta va a la bandeja de salida con envío programado; antes de enviar se revisa que no haya pausa ni mensajes nuevos.

Detalles completos (esquema SQL, cola, Compose, respaldos) en [`ARCHITECTURE.md`](./WTM-Docs/documentación/ARCHITECTURE.md).

---

## Requisitos

- Docker y Docker Compose v2 (en Windows: WSL2 con integración de Docker Desktop).
- Clave de API de OpenRouter u otro proveedor de LLM.
- Un número de WhatsApp **dedicado** para pruebas (staging).
- Para producción: VPS de 4 GB de RAM, dominio y DNS.

## Inicio rápido (desarrollo local)

```bash
# 1. Clonar
git clone <URL_DEL_REPO> wtm
cd wtm

# 2. Variables
cp .env.example .env      # completa contraseñas y claves

# 3. Levantar servicios (postgres, redis x2, evolution-api, backend, worker)
docker compose up -d
#    Caddy es solo para producción y vive en el perfil "production":
#    docker compose --profile production up -d

# 4. Migraciones
docker compose exec backend alembic upgrade head

# 5. Cargar el plan base y un negocio de prueba
docker compose exec backend python -m scripts.seed_plans
docker compose exec backend python -m scripts.create_business \
  --name "Barbería Demo" --phone 573001234567 --instance demo --plan base

# 6. Crear la instancia en Evolution API, escanear el QR y apuntar el webhook a
#    http://backend:3000/webhook/demo   (con el secreto del negocio)
```

> Los comandos de `scripts/` son parte del plan del MVP; ajústalos a lo que implementes.

### Variables de entorno (principales)

| Variable | Descripción |
|---|---|
| `POSTGRES_PASSWORD`, `APP_DB_PASSWORD`, `EVOLUTION_DB_PASSWORD` | Contraseñas de Postgres |
| `EVOLUTION_API_KEY` | API key de Evolution API |
| `WEBHOOK_SECRET` | Secreto base para firmar/validar webhooks (se deriva uno por negocio) |
| `ADMIN_TOKEN` | Token del API `/admin` (si está vacío se usa `WEBHOOK_SECRET`) |
| `REDIS_QUEUE_URL` | Redis de la cola (AOF, `noeviction`) |
| `LLM_PROVIDER` / `LLM_API_KEY` / `LLM_MODEL` | Proveedor (p. ej. OpenRouter), clave y modelo |
| `LLM_FALLBACK_MODEL` | Modelo de respaldo (implementado, **apagado** por defecto) |
| `STT_API_KEY` | Transcripción de voz (habilitada por el plan `base`) |
| `TELEGRAM_BOT_TOKEN` | Bot de Telegram (opcional) |
| `BACKUP_*` | Destino y clave de cifrado de respaldos |
| `DOMAIN_API` / `DOMAIN_EVO` | Dominios para Caddy (producción) |

Nunca subas `.env` al repositorio.

---

## Estructura del repositorio

```
.
├── WTM-Back/              # backend FastAPI + worker ARQ (misma imagen)
│   ├── src/
│   │   ├── main.py        # entrypoint FastAPI
│   │   ├── composition.py # contenedor de dependencias
│   │   ├── api/           # webhook, admin, health
│   │   ├── workers/       # settings ARQ, jobs y cron
│   │   ├── modules/       # tenancy, catalog, booking, conversations, metering
│   │   ├── integrations/  # channels, consoles, llm, stt
│   │   ├── shared/        # config, db, security, queue, audit, domain
│   │   └── migrations/    # Alembic
│   ├── scripts/           # seed_plans, create_business, ...
│   ├── tests/             # unit, integration, e2e
│   └── Dockerfile
├── WTM-Front/             # reservado para el panel web (fase posterior)
├── WTM-Docs/
│   ├── documentación/     # ARCHITECTURE, DESIGN, PLAN, NEGOCIO, Legal
│   ├── funcionales/       # COMO_ARRANCAR
│   └── diagramas/         # modelo-datos.html
├── WTM-DB/                # script de inicialización de bases y usuarios
├── docker-compose.yml
├── .env.example
└── README.md
```

---

## Documentación

| Documento | Contenido |
|---|---|
| [`ARCHITECTURE.md`](./WTM-Docs/documentación/ARCHITECTURE.md) | Topología, monolito modular, módulos, puertos, configuración por capas, esquema PostgreSQL, flujo, cola, Compose y respaldos. |
| [`DESIGN.md`](./WTM-Docs/documentación/DESIGN.md) | Decisiones técnicas, límites de módulos, reglas del pipeline, agenda, traspaso, voz, seguridad y pruebas. |
| [`PLAN.md`](./WTM-Docs/documentación/PLAN.md) | Plan de implementación y desarrollo por fases, con entregables y criterios de aceptación. |
| [`NEGOCIO.md`](./WTM-Docs/documentación/NEGOCIO.md) | Modelo de servicio, alcance, plan único actual, costos operativos, onboarding e indicadores. |
| [`Legal.md`](./WTM-Docs/documentación/Legal.md) | Protección de datos (Colombia), cartel con QR, subencargados, WhatsApp/Meta, contratos y checklist. |
| [`modelo-datos.html`](./WTM-Docs/diagramas/modelo-datos.html) | Diagramas interactivos: ER completo, mapa por módulo, relaciones e invariantes y flujo de datos. |

---

## Alta de un nuevo negocio (resumen)

1. Registrar el negocio (número, zona horaria) y su **prompt** (estilo con ejemplos reales de mensajes del operador).
2. Cargar **servicios, recursos, horarios y excepciones** (editables luego por Telegram/panel).
3. Crear la instancia en Evolution API, vincular el número y configurar el webhook.
4. Configurar **consolas del humano** (app de WhatsApp, Telegram si aplica) y complementos (voz).
5. Firmar el contrato SaaS y el anexo de transmisión de datos; publicar la política de datos.
6. Imprimir el **cartel con QR de WhatsApp (mensaje prellenado)** y colocar el enlace en el perfil.
7. Probar en **staging** (consulta, reserva, cancelación, traspaso, recordatorio, audio si aplica).

## Operación

- **Respaldos:** `pg_dump` diario de `app` y `evolution` + exportación por negocio (`backups/<numero>/<fecha>`), **cifrados** y fuera del VPS; restauración probada.
- **Salud:** `/health`, alerta de instancias desconectadas, mensajes pendientes antiguos y envíos `failed`.
- **Trazabilidad:** `correlation_id` por mensaje en webhook, jobs, LLM y envío.
- **Seguridad:** solo Caddy expone puertos; webhook con secreto; aislamiento por `business_id`.
- **Costos:** revisar `llm_usage` semanalmente.

## Consideraciones legales (resumen)

El negocio es *Responsable* de los datos y este servicio es *Encargado*: se requiere contrato de transmisión, aviso de tratamiento (cartel con QR y respaldo en el primer contacto) y política de retención. El uso de Evolution por QR **no es un canal oficial de WhatsApp** y conlleva riesgo de bloqueo. El asistente se presenta como virtual y no finge ser una persona. Lee [`Legal.md`](./WTM-Docs/documentación/Legal.md) antes de vender. Este README no es asesoría legal.

## Pruebas

```bash
docker compose exec backend pytest
```

Prioridades: idempotencia de webhooks y de envío, doble reserva y reservas provisionales, zonas horarias, aislamiento entre negocios, recordatorios, herramientas del LLM con parámetros inválidos y simulador de conversaciones con canal falso.

## Hoja de ruta

El detalle, los entregables y los criterios de aceptación están en [`PLAN.md`](./WTM-Docs/documentación/PLAN.md).

- [ ] **Fase 0:** esqueleto ejecutable (`shared`, configuración, DB, migraciones, `/health`, worker).
- [ ] **Fase 1:** tenancy y catálogo (plan `base`, configuración efectiva, servicios y horarios).
- [ ] **Fase 2:** booking (huecos, holds, citas, cancelación y reagendamiento).
- [ ] **Fase 3:** conversaciones e integraciones (webhook, pipeline, LLM, canal falso y Evolution).
- [ ] **Fase 4:** audio, traspaso y medición.
- [ ] **Fase 5:** hardening (recuperación, respaldos, alertas, aislamiento).
- [ ] **Fase 6:** staging y producción con negocios reales.

**Diferido a propósito:** planes de pago y facturación, panel web, API oficial/coexistencia, baja de clientes (BAJA), Chatwoot, puente Telegram ↔ Evolution y modelo de respaldo operativo. El esquema y los puertos quedan preparados para incorporarlos.

## Contribuir

1. Rama desde `main`: `git checkout -b feature/nombre`.
2. Cambios de esquema **solo** con migraciones Alembic.
3. Toda consulta filtra por `business_id`; añade pruebas de aislamiento cuando toques repositorios.
4. Añade pruebas para la lógica nueva.
5. En el pull request, indica el impacto en datos personales si lo hay.

## Licencia

Por definir. Hasta decidirla, todos los derechos están reservados. Revisa las licencias de Evolution API y n8n antes de redistribuir o incluirlos en un producto comercial (ver `Legal.md`).
