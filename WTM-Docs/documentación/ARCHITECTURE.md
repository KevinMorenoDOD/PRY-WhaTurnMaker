# ARCHITECTURE.md — Arquitectura del sistema

**Versión:** 4.0
**Alcance:** cómo está construido el sistema: topología, módulos, puertos, datos, flujos y despliegue.
**Stack:** Evolution API (WhatsApp) · FastAPI · PostgreSQL · Redis · ARQ · Caddy · LLM vía OpenRouter o API directa.

> Documentos relacionados: `DESIGN.md` (decisiones y reglas), `PLAN.md` (plan de implementación), `NEGOCIO.md` (modelo de servicio), `Legal.md` (aspectos legales).
> Lo que está **diferido a propósito** se lista en la sección 15.

---

## 1. Topología

```mermaid
graph TD
    Client[Cliente de WhatsApp] <--> EvoAPI[Evolution API<br/>1 instancia por tenant]

    subgraph VPS / WSL (Docker)
        Caddy[Caddy - HTTPS]
        EvoAPI -->|webhook| API[Backend FastAPI]
        API -->|guarda| PG[(PostgreSQL)]
        API -->|encola IDs| RQ[(Redis cola - AOF, noeviction)]
        RQ --> Worker[Worker ARQ]
        Worker <--> PG
        Worker -->|sendText / presencia| EvoAPI
        EvoAPI <--> PG
        EvoAPI <--> RE[(Redis Evolution - caché)]
        Caddy --> API
        Caddy --> EvoAPI
    end

    Worker <-->|API Key| LLM[OpenRouter / OpenAI / Anthropic]
    Worker -.->|opcional| TG[Telegram - consola del operador]
    Worker -.->|módulo listo, no desplegado| CW[Chatwoot]
```

### Componentes

| Componente | Responsabilidad |
|---|---|
| **Evolution API** | Un solo despliegue con **una instancia por tenant** (cada una es una sesión de WhatsApp con su número). Entrega webhooks y envía mensajes. |
| **Backend FastAPI** | Recibe webhooks (los valida, filtra y guarda), expone la administración y encola trabajos. No ejecuta el LLM dentro de la petición. |
| **Worker ARQ** | Procesa conversaciones, llama al LLM, programa y envía respuestas, recordatorios y mantenimiento. Mismo código que el backend, otro proceso. |
| **PostgreSQL** | Una instancia, dos bases: `evolution` (la gestiona Evolution) y `app` (datos del negocio). |
| **Redis (cola)** | Broker de ARQ, locks por cliente y debounce. Con persistencia (AOF) y política `noeviction`. |
| **Redis (Evolution)** | Caché de Evolution. Puede expulsar claves. **Separado** del de la cola. |
| **Caddy** | Único punto expuesto (80/443), HTTPS automático. |
| **LLM** | Acceso por OpenRouter durante pruebas; proveedor final por definir antes de producción. |
| **Telegram (opcional)** | Consola del operador: avisos de traspaso. Activable por tenant. |
| **Chatwoot** | Se deja una interfaz `HumanConsole` lista; **no se despliega**. |
| **n8n** | Opcional y fuera del flujo crítico. |

> **Alternativa a ARQ:** Procrastinate (cola sobre Postgres) elimina el segundo Redis y permite encolar dentro de la misma transacción que guarda el mensaje. Se descartó por tener menos ejemplos con FastAPI; puede reconsiderarse.

---

## 2. Multi-tenant: cómo se identifica el negocio

| Canal | Cómo se resuelve el tenant |
|---|---|
| Evolution (QR) | El webhook de cada instancia apunta a `POST /webhook/{instance}`. El backend busca `businesses.instance_name`. Además valida que el nombre de instancia del payload coincida con el de la URL y usa un secreto por tenant. |
| API oficial (Cloud API) | Se usa el `phone_number_id` del payload, guardado en `businesses.channel_config`. |
| Coexistencia (Cloud API + app Business) | Igual que la API oficial; los mensajes enviados desde la app llegan como *echoes* y se tratan como mensajes del humano. |

**Llave estable:** `businesses.id`, con `phone_number` como identificador natural **único**. El `instance_name` es un atributo editable (si se recrea la sesión, el tenant y sus datos siguen intactos). Servicios, recursos, citas, respaldos y configuración se asocian a `business_id`/número, **nunca a la sesión**.

Refuerzos: toda consulta filtra por `business_id` (los repositorios obligan el parámetro), pruebas automáticas de aislamiento y, opcionalmente, *Row Level Security* en Postgres.

---

## 3. Arquitectura de la aplicación

**Es un monolito modular.** Un solo repositorio, una sola base `app`, un solo release. Se despliega como **dos procesos con la misma imagen**:

```mermaid
graph LR
    subgraph "Una imagen, un código"
        SRC["src/"]
    end
    SRC --> B["backend<br/>uvicorn src.main:app"]
    SRC --> W["worker<br/>arq src.workers.settings.WorkerSettings"]
    B --> PG[(PostgreSQL app)]
    W --> PG
    B --> RQ[(Redis cola)]
    W --> RQ
```

| Decisión | Motivo |
|---|---|
| Un solo código para backend y worker | Evita duplicar modelos, configuración y lógica. |
| Dos procesos | El webhook responde rápido; el trabajo pesado (LLM, envíos, cron) va al worker. |
| Un solo Postgres `app` | Transacciones simples y restricciones avanzadas; el aislamiento es por `business_id`. |
| Sin microservicios | El dominio es pequeño y cambiante; la complejidad operativa no se justifica. |
| Módulos con puertos | Permite separar responsabilidades sin pagar el costo de una red. |

**Escalado:** se pueden levantar más workers (`docker compose up --scale worker=N`) sin cambiar código, porque la cola y el lock viven en Redis y el estado en Postgres.

---

## 4. Estructura de módulos

```
WTM-Back/
├── src/
│   ├── main.py                     # entrypoint FastAPI
│   ├── composition.py              # contenedor: repos, adaptadores y casos de uso
│   ├── api/                        # composición HTTP (fino)
│   │   ├── router.py
│   │   ├── webhook.py              # POST /webhook/{instance}
│   │   ├── admin.py                # /admin/*
│   │   └── health.py
│   ├── workers/                    # composición de jobs (fino)
│   │   ├── settings.py             # WorkerSettings de ARQ
│   │   ├── jobs.py                 # funciones que delegan en casos de uso
│   │   └── cron.py
│   ├── modules/
│   │   ├── tenancy/                # planes, negocios, settings, addons
│   │   ├── catalog/                # servicios, recursos, reglas, excepciones
│   │   ├── booking/                # citas, holds, huecos, recordatorios
│   │   ├── conversations/          # customers, messages, outbound, prompts, handoff, LLM
│   │   └── metering/               # consumo de LLM/STT y topes
│   ├── integrations/               # adaptadores de salida externos
│   │   ├── channels/               # evolution, cloud_api, fake
│   │   ├── consoles/               # whatsapp_app, telegram, chatwoot
│   │   ├── llm/                    # cliente y OpenRouter
│   │   └── stt/                    # transcripción
│   ├── shared/                     # solo transversal real
│   │   ├── config/                 # settings, logging
│   │   ├── db/                     # engine, unit of work, base, metadata
│   │   ├── security/               # secreto de webhook, admin token
│   │   ├── queue/                  # pool ARQ, enqueue
│   │   ├── audit/                  # audit_log
│   │   └── domain/                 # errores, clock, ids, tenant context
│   └── migrations/                 # una sola historia Alembic
├── scripts/
├── tests/
│   ├── unit/
│   ├── integration/
│   └── e2e/
└── Dockerfile
```

### Forma interna de cada módulo

```
modules/booking/
├── __init__.py            # contrato público del módulo
├── api.py                 # fachada para otros módulos (opcional)
├── domain/
│   ├── model.py           # entidades y value objects puros
│   ├── rules.py           # reglas de negocio sin framework
│   └── errors.py          # excepciones propias del módulo
├── application/
│   ├── ports.py           # Protocol: repositorios y gateways
│   ├── use_cases.py       # casos de uso (o un archivo por caso)
│   └── dto.py             # entrada/salida de los casos de uso
├── infrastructure/
│   ├── models.py          # tablas SQLAlchemy del módulo
│   └── repositories.py    # implementa ports.py
└── interfaces/
    └── http.py            # router FastAPI, montado desde api/router.py
```

### Responsabilidad y propiedad de datos

| Módulo | Responsabilidad | Tablas que posee |
|---|---|---|
| `tenancy` | Identidad del tenant, configuración efectiva, plan y estado. | `plans`, `businesses`, `business_settings`, `business_addons` |
| `catalog` | Qué vende el negocio y cuándo trabaja. Datos editables; el LLM solo lee. | `services`, `resources`, `resource_services`, `availability_rules`, `schedule_exceptions` |
| `booking` | Huecos, reservas provisionales, citas, cancelación, reagendamiento y recordatorios. | `appointments` |
| `conversations` | Pipeline del mensaje, contexto, LLM, bandejas, traspaso, resumen y prompts. | `customers`, `messages`, `outbound_messages`, `handoffs`, `prompt_versions` |
| `metering` | Medición de consumo y consulta de topes. No decide comportamiento. | `llm_usage` |
| `shared` | Infraestructura transversal y auditoría. | `audit_log` |
| `integrations` | Traducción a sistemas externos. Sin reglas de negocio. | Ninguna |

**Una tabla tiene un solo dueño.** Si otro módulo necesita sus datos, pasa por el caso de uso o el puerto del dueño, nunca por su repositorio.

### Dependencias entre módulos

```mermaid
graph LR
    API["api/"] --> TEN[tenancy]
    API --> CAT[catalog]
    API --> BOOK[booking]
    API --> CONV[conversations]
    API --> MET[metering]
    WRK["workers/"] --> CONV
    WRK --> BOOK
    CONV --> BOOK
    CONV --> MET
    CONV --> TEN
    BOOK -.->|CatalogReader| CAT
    CONV -.->|puertos| INT["integrations/"]
    SH["shared/"] -.->|transversal| API
```

- `conversations` orquesta; no calcula huecos.
- `booking` decide la agenda; no envía mensajes.
- `catalog` entrega datos; no conoce citas.
- `metering` mide; no bloquea por sí mismo.
- `integrations` implementa puertos; no importa módulos.

---

## 5. Puertos y adaptadores

Los puertos se declaran con `typing.Protocol` en el módulo que los **consume**. El adaptador vive en `integrations/` o en la infraestructura del propio módulo.

```python
# modules/conversations/application/ports.py
from typing import Protocol

class MessageSender(Protocol):
    async def send_text(self, business_id: str, phone: str, text: str) -> str: ...
    async def set_presence(self, business_id: str, phone: str, state: str) -> None: ...
```

```python
# integrations/channels/evolution.py
class EvolutionChannel:
    async def send_text(self, business_id: str, phone: str, text: str) -> str:
        ...
```

| Puerto | Consumidor | Adaptadores |
|---|---|---|
| `MessageSender` | `conversations` | `integrations/channels/evolution.py`, `fake.py` |
| `OwnerNotifier` | `conversations` (handoff) | `integrations/consoles/whatsapp_app.py`, `telegram.py` |
| `LlmClient` | `conversations` | `integrations/llm/openrouter.py` |
| `Transcriber` | `conversations` (voz) | `integrations/stt/` |
| `CatalogReader` | `booking` | fachada de `catalog` |
| `BusinessPolicy` | `conversations` | fachada de `tenancy` |
| `UsageRecorder` | `conversations` | fachada de `metering` |
| `*Repository` | cada módulo | `modules/*/infrastructure/repositories.py` |

**Regla:** el puerto describe lo que el consumidor necesita, no lo que el proveedor ofrece. Por eso `conversations` define `MessageSender` con dos métodos y no una interfaz gigante de canal.

---

## 6. Reglas de dependencia

1. **Dirección:** `api/workers → modules/*/application → modules/*/domain`. La infraestructura implementa los puertos; nada hacia adentro importa infraestructura, SQLAlchemy ni FastAPI.
2. **Sin imports cruzados internos:** un módulo consume a otro solo por su fachada pública (`modules/<otro>/api.py`) o por un `Protocol` que el consumidor declara e inyecta en composición.
3. **`shared` no importa módulos.** Si lo hiciera, se rompe la dirección.
4. **`integrations` no importa módulos.** Implementa los puertos de forma estructural.
5. **Composición explícita:** `src/composition.py` construye repositorios, adaptadores y casos de uso. `api/deps.py` y `workers/settings.py` lo consumen.
6. **Transacción = caso de uso.** El `UnitOfWork` se abre en el caso de uso, no en el repositorio.
7. **`business_id` obligatorio** en toda firma de repositorio. No hay contexto global mutable.
8. **Postgres primero, cola después.** El webhook persiste y luego encola; nunca llama al LLM.
9. **El LLM solo actúa por herramientas** con parámetros validados; el `customer_id` lo inyecta el backend.
10. **Los efectos secundarios no bloquean el flujo crítico:** notificaciones, resumen y medición pueden ir por cola; la agenda y el envío son síncronos.

### Flujo de una llamada entre módulos

```mermaid
sequenceDiagram
    participant W as Worker
    participant C as conversations
    participant B as booking
    participant K as catalog
    W->>C: process_conversation(customer_id)
    C->>C: contexto + LLM
    C->>B: check_availability(service, fecha)
    B->>K: reglas y excepciones (CatalogReader)
    K-->>B: datos
    B-->>C: huecos
    C->>B: hold_slot(...)
    B-->>C: hold_id
    C->>B: book_appointment(hold_id)
    B-->>C: cita confirmada
    C->>C: outbound + send_reply
```

---

## 7. Configuración efectiva

La configuración de un tenant se calcula así y se valida con Pydantic (con caché corta):

```
defaults del código  ←  plans.features  ←  business_settings.config
```

**Etapa actual:** existe un único plan `base` con todas las funciones habilitadas, sin precio y sin topes. `businesses.plan_id` apunta a `base`. La cadena ya soporta más planes; introducirlos es un cambio de datos, no de código.

Ejemplo de `plans.features` del plan `base`:

```json
{
  "channel": { "type": "evolution_qr" },
  "voice_transcription": true,
  "reminders": { "enabled": true, "max_offsets": 2 },
  "handoff": { "consoles_allowed": ["whatsapp_app", "telegram"] },
  "summary": true,
  "reply_delay": { "mode": "human_like" }
}
```

Ejemplo de `business_settings.config` (JSON):

```json
{
  "reply_delay": {
    "mode": "human_like",
    "read_s": [2, 6],
    "chars_per_second": 25,
    "typing_cap_s": 12,
    "typing_presence": true,
    "split_long_messages": true
  },
  "handoff": {
    "customer_message_variants": ["Dame un momento 🙌", "Un momento y te confirmo"],
    "no_response_timeout_min": 15,
    "pause_hours": 12,
    "consoles": {
      "whatsapp_app": { "enabled": true },
      "telegram":     { "enabled": true, "chat_id": null, "can_reply": false },
      "chatwoot":     { "enabled": false }
    }
  },
  "reminders": { "enabled": true, "offsets_hours": [24, 2] },
  "stale_message_max_age_min": 120,
  "channel": { "type": "evolution_qr", "coexistence": false }
}
```

---

## 8. Modelo de datos (base `app`)

Todos los timestamps son `timestamptz` (UTC). La zona horaria vive en `businesses.timezone`. Los cambios de esquema se hacen solo con Alembic.

> Representación interactiva: [`../diagramas/modelo-datos.html`](../diagramas/modelo-datos.html).

```sql
CREATE EXTENSION IF NOT EXISTS btree_gist;
CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ───────── Tenancy: plan, negocio y configuración ─────────
CREATE TABLE plans (
    id                       text PRIMARY KEY,           -- 'base' (etapa actual)
    name                     text NOT NULL,
    price_usd                numeric(8,2),               -- NULL = sin cobro
    llm_model                text NOT NULL,
    llm_fallback_model       text,                       -- implementado, apagado por ahora
    channel_type             text NOT NULL CHECK (channel_type IN ('evolution_qr','cloud_api')),
    max_conversations_month  int,                        -- NULL = sin tope
    max_llm_cost_usd_month   numeric(8,2),               -- NULL = sin tope
    max_resources            int,                        -- NULL = sin tope
    features                 jsonb NOT NULL DEFAULT '{}',
    created_at               timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE businesses (
    id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name             text NOT NULL,
    vertical         text NOT NULL DEFAULT 'general',    -- barberia, clinica, estetica...
    phone_number     text NOT NULL UNIQUE,               -- llave natural estable
    instance_name    text UNIQUE,                        -- sesión de Evolution (editable)
    timezone         text NOT NULL DEFAULT 'America/Bogota',
    plan_id          text REFERENCES plans(id),          -- en la práctica: 'base'
    channel_type     text NOT NULL DEFAULT 'evolution_qr'
                     CHECK (channel_type IN ('evolution_qr','cloud_api')),
    channel_config   jsonb,                              -- secretos cifrados / phone_number_id
    owner_notify_phone text,
    status           text NOT NULL DEFAULT 'active'
                     CHECK (status IN ('trial','active','past_due','suspended','cancelled')),
    plan_started_at  timestamptz,
    created_at       timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE business_settings (
    business_id  uuid PRIMARY KEY REFERENCES businesses(id) ON DELETE CASCADE,
    config       jsonb NOT NULL DEFAULT '{}',
    updated_at   timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE business_addons (               -- complementos (p. ej. 'voice_transcription')
    business_id  uuid NOT NULL REFERENCES businesses(id) ON DELETE CASCADE,
    addon        text NOT NULL,
    is_active    boolean NOT NULL DEFAULT true,
    config       jsonb NOT NULL DEFAULT '{}',
    PRIMARY KEY (business_id, addon)
);

-- ───────── Prompts versionados ─────────
CREATE TABLE prompt_versions (
    id           bigserial PRIMARY KEY,
    business_id  uuid REFERENCES businesses(id) ON DELETE CASCADE,   -- NULL = base global
    kind         text NOT NULL CHECK (kind IN ('system','style_examples')),
    version      int  NOT NULL,
    content      text NOT NULL,
    is_active    boolean NOT NULL DEFAULT false,
    created_by   text,
    created_at   timestamptz NOT NULL DEFAULT now(),
    UNIQUE (business_id, kind, version)
);
CREATE UNIQUE INDEX ux_prompt_active ON prompt_versions
    (COALESCE(business_id, '00000000-0000-0000-0000-000000000000'::uuid), kind)
    WHERE is_active;

-- ───────── Catálogo y agenda (editables por cada tenant) ─────────
CREATE TABLE services (
    id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    business_id   uuid NOT NULL REFERENCES businesses(id) ON DELETE CASCADE,
    name          text NOT NULL,
    description   text,
    duration_min  int  NOT NULL CHECK (duration_min > 0),
    buffer_min    int  NOT NULL DEFAULT 0 CHECK (buffer_min >= 0),
    price         numeric(12,2),
    currency      text NOT NULL DEFAULT 'COP',
    is_active     boolean NOT NULL DEFAULT true,
    sort_order    int NOT NULL DEFAULT 0
);

CREATE TABLE resources (                      -- profesional, sala, puesto, equipo...
    id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    business_id  uuid NOT NULL REFERENCES businesses(id) ON DELETE CASCADE,
    name         text NOT NULL,
    kind         text NOT NULL DEFAULT 'professional',
    is_active    boolean NOT NULL DEFAULT true
);

CREATE TABLE resource_services (              -- qué recurso presta qué servicio
    resource_id  uuid NOT NULL REFERENCES resources(id) ON DELETE CASCADE,
    service_id   uuid NOT NULL REFERENCES services(id)  ON DELETE CASCADE,
    PRIMARY KEY (resource_id, service_id)
);

CREATE TABLE availability_rules (             -- horario semanal (pausa de almuerzo = 2 filas)
    id          bigserial PRIMARY KEY,
    resource_id uuid NOT NULL REFERENCES resources(id) ON DELETE CASCADE,
    weekday     smallint NOT NULL CHECK (weekday BETWEEN 1 AND 7),   -- 1 = lunes
    start_time  time NOT NULL,
    end_time    time NOT NULL,
    CHECK (end_time > start_time)
);

CREATE TABLE schedule_exceptions (            -- festivos, vacaciones, bloqueos, aperturas extra
    id           bigserial PRIMARY KEY,
    business_id  uuid NOT NULL REFERENCES businesses(id) ON DELETE CASCADE,
    resource_id  uuid REFERENCES resources(id) ON DELETE CASCADE,    -- NULL = todo el negocio
    kind         text NOT NULL CHECK (kind IN ('closed','extra_open')),
    starts_at    timestamptz NOT NULL,
    ends_at      timestamptz NOT NULL,
    reason       text,
    created_at   timestamptz NOT NULL DEFAULT now(),
    CHECK (ends_at > starts_at)
);

-- ───────── Clientes y mensajería ─────────
CREATE TABLE customers (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    business_id         uuid NOT NULL REFERENCES businesses(id) ON DELETE CASCADE,
    phone_number        text NOT NULL,
    display_name        text,
    summary             text,
    bot_paused          boolean NOT NULL DEFAULT false,
    paused_until        timestamptz,
    consent_at          timestamptz,
    consent_source      text,              -- 'qr_poster' | 'first_message_notice' | ...
    consent_message_id  text,
    policy_version      text,
    opted_out           boolean NOT NULL DEFAULT false,   -- funcionalidad diferida (BAJA)
    created_at          timestamptz NOT NULL DEFAULT now(),
    UNIQUE (business_id, phone_number)
);

CREATE TABLE messages (                       -- bandeja de entrada/historial durable
    id             bigserial PRIMARY KEY,
    business_id    uuid NOT NULL REFERENCES businesses(id) ON DELETE CASCADE,
    customer_id    uuid NOT NULL REFERENCES customers(id) ON DELETE CASCADE,
    direction      text NOT NULL CHECK (direction IN ('in','out')),
    role           text NOT NULL CHECK (role IN ('user','assistant','human')),
    wa_message_id  text,
    content_type   text NOT NULL DEFAULT 'text',          -- text | audio | image | ...
    content        text NOT NULL,                         -- para audio: la transcripción
    correlation_id uuid NOT NULL DEFAULT gen_random_uuid(),
    processed_at   timestamptz,                           -- NULL = pendiente de procesar
    created_at     timestamptz NOT NULL DEFAULT now(),
    UNIQUE (business_id, wa_message_id)
);
CREATE INDEX idx_messages_customer_time ON messages (customer_id, created_at DESC);
CREATE INDEX idx_messages_pending ON messages (business_id, customer_id) WHERE processed_at IS NULL;

CREATE TABLE outbound_messages (              -- bandeja de salida con envío programado
    id             bigserial PRIMARY KEY,
    business_id    uuid NOT NULL REFERENCES businesses(id) ON DELETE CASCADE,
    customer_id    uuid NOT NULL REFERENCES customers(id) ON DELETE CASCADE,
    correlation_id uuid NOT NULL,
    content        text NOT NULL,
    status         text NOT NULL DEFAULT 'pending'
                   CHECK (status IN ('pending','sending','sent','failed','cancelled')),
    scheduled_at   timestamptz NOT NULL,
    sent_at        timestamptz,
    wa_message_id  text,
    attempts       int NOT NULL DEFAULT 0,
    last_error     text,
    created_at     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_outbound_due ON outbound_messages (status, scheduled_at);

-- ───────── Citas ─────────
CREATE TABLE appointments (
    id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    business_id       uuid NOT NULL REFERENCES businesses(id) ON DELETE CASCADE,
    customer_id       uuid NOT NULL REFERENCES customers(id) ON DELETE CASCADE,
    resource_id       uuid NOT NULL REFERENCES resources(id),
    service_id        uuid NOT NULL REFERENCES services(id),
    starts_at         timestamptz NOT NULL,
    ends_at           timestamptz NOT NULL,
    status            text NOT NULL DEFAULT 'held'
                      CHECK (status IN ('held','confirmed','cancelled','expired','completed','no_show')),
    hold_expires_at   timestamptz,                        -- reserva provisional
    reminder_at       timestamptz,                        -- próximo recordatorio
    reminder_sent_at  timestamptz,
    notes             text,
    created_at        timestamptz NOT NULL DEFAULT now(),
    CHECK (ends_at > starts_at),
    EXCLUDE USING gist (
        resource_id WITH =,
        tstzrange(starts_at, ends_at) WITH &&
    ) WHERE (status IN ('held','confirmed'))
);
CREATE INDEX idx_appt_business_time ON appointments (business_id, starts_at);
CREATE INDEX idx_appt_reminders ON appointments (reminder_at) WHERE status = 'confirmed' AND reminder_sent_at IS NULL;

-- ───────── Traspasos, consumo y auditoría ─────────
CREATE TABLE handoffs (
    id           bigserial PRIMARY KEY,
    business_id  uuid NOT NULL REFERENCES businesses(id) ON DELETE CASCADE,
    customer_id  uuid NOT NULL REFERENCES customers(id) ON DELETE CASCADE,
    category     text NOT NULL,        -- specific_advice | complaint | out_of_scope | urgent | explicit_request
    reason       text,
    created_at   timestamptz NOT NULL DEFAULT now(),
    resolved_at  timestamptz
);

CREATE TABLE llm_usage (
    id            bigserial PRIMARY KEY,
    business_id   uuid NOT NULL REFERENCES businesses(id) ON DELETE CASCADE,
    customer_id   uuid REFERENCES customers(id) ON DELETE SET NULL,
    kind          text NOT NULL DEFAULT 'chat',        -- chat | summary | stt
    model         text NOT NULL,
    tokens_in     int NOT NULL DEFAULT 0,
    tokens_out    int NOT NULL DEFAULT 0,
    audio_seconds int NOT NULL DEFAULT 0,
    cost_usd      numeric(10,6),
    created_at    timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_usage_business_time ON llm_usage (business_id, created_at);

CREATE TABLE audit_log (
    id           bigserial PRIMARY KEY,
    business_id  uuid REFERENCES businesses(id) ON DELETE SET NULL,
    actor        text NOT NULL,                        -- 'owner:telegram', 'admin', 'system'
    action       text NOT NULL,
    detail       jsonb,
    created_at   timestamptz NOT NULL DEFAULT now()
);
```

### Notas de diseño del esquema

- **Doble reserva:** la restricción `EXCLUDE` es **por recurso** (no por negocio). Cubre `held` y `confirmed`.
- **Reservas provisionales:** Postgres no permite usar `now()` en la restricción, por lo que un cron marca `held → expired` al vencer `hold_expires_at`, y `booking` expira las reservas vencidas del recurso dentro de la misma transacción antes de intentar reservar.
- Para negocios con un solo profesional, se crea un único recurso implícito.
- `services`, `resources`, `availability_rules` y `schedule_exceptions` se editan desde la administración; el LLM solo los **lee**.
- **Plan único:** se siembra una fila `base` con `price_usd = NULL`, topes `NULL` y `features` con WhatsApp y voz habilitados. El esquema ya soporta varios planes sin cambios estructurales.
- **Voz:** habilitada por el plan `base`; `business_addons` queda para granularidad futura.

---

## 9. Flujo del mensaje (extremo a extremo)

```mermaid
sequenceDiagram
    participant C as Cliente
    participant E as Evolution API
    participant A as api/webhook
    participant T as tenancy
    participant DB as PostgreSQL
    participant Q as Redis/ARQ
    participant W as conversations (worker)
    participant L as LLM
    participant B as booking
    participant K as catalog
    participant M as metering

    C->>E: mensaje
    E->>A: webhook
    A->>T: resolver tenant y validar secreto
    A->>A: filtrar y deduplicar
    A->>DB: INSERT messages (processed_at = NULL)
    A->>Q: encola process_conversation (debounce)
    A-->>E: 200 OK
    Q->>W: process_conversation(customer)
    W->>T: estado y límites
    W->>M: check_quota
    W->>DB: lock por cliente, lee mensajes pendientes
    W->>W: chequeos: pausa, tipo de mensaje, antigüedad
    W->>L: contexto + herramientas
    L-->>W: tool calls / respuesta
    W->>B: check_availability / hold / book
    B->>K: reglas y excepciones (puerto)
    K-->>B: datos
    B-->>W: resultado
    W->>DB: INSERT outbound_messages (scheduled_at)
    W->>Q: encola send_reply (run_at)
    Q->>W: send_reply
    W->>W: ¿pausa? ¿mensajes nuevos?
    W->>E: presencia "escribiendo" + sendText
    W->>DB: sent, wa_message_id
    W->>M: record(llm_usage)
```

**Paso a paso**

1. **Webhook (`api/webhook`):** valida el secreto, resuelve el tenant (`tenancy`), filtra (`fromMe`, grupos, estados, reacciones) y descarta duplicados por `wa_message_id`. Responde 200 al instante.
2. **Guardado durable (`conversations`):** el mensaje va a `messages` con `processed_at = NULL`. Redis solo transporta IDs.
3. **Encolado y debounce:** `process_conversation` se encola con unos segundos de retraso; si llegan más mensajes del mismo cliente, se difiere de nuevo.
4. **Chequeos previos (código, sin LLM):** estado del tenant (`tenancy`), topes (`metering`), `bot_paused`, palabras de traspaso, antigüedad del mensaje, tipo de mensaje (audio → transcripción; imagen u otros → cortesía o traspaso).
5. **Contexto (`conversations`):** prompt activo y ejemplos de voz (`prompt_versions`), resumen del cliente, últimos N mensajes, servicios, fecha y hora local, excepciones próximas.
6. **LLM con herramientas** (bucle con límite de iteraciones): `list_services`, `check_availability`, `hold_slot`, `book_appointment`, `cancel_appointment`, `reschedule_appointment`, `request_human`. Los parámetros se validan y `customer_id` lo inyecta el backend.
7. **Respuesta a la bandeja de salida** (`outbound_messages`), con `scheduled_at = inicio + max(0, retraso_objetivo − tiempo_ya_transcurrido)`.
8. **Envío (`send_reply`):** toma la fila con cambio atómico `pending → sending`, revisa de nuevo pausa y mensajes nuevos, envía presencia y el texto, guarda el `wa_message_id` **antes** de considerar enviado y marca `sent`.
9. **Posproceso:** `llm_usage`, `processed_at`, actualización del resumen y programación de recordatorios.

**Dos puntos de control de pausa:** antes de llamar al LLM y antes de enviar. Si el operador tomó la conversación mientras se generaba la respuesta, esta se cancela.

---

## 10. Asignación de turnos (determinista)

La conversación sirve para entender *qué quiere* el cliente. La asignación la decide `booking`:

1. **Cálculo de huecos** por recurso: reglas semanales − excepciones (`closed`) + aperturas extra − citas existentes (`held`/`confirmed`), usando la duración del servicio más `buffer_min`.
2. **Reserva provisional** (`held`, con `hold_expires_at`, p. ej. 10 minutos) al proponer o elegir un hueco.
3. **Confirmación explícita** del cliente → `confirmed`, se calcula `reminder_at`.
4. Si dos personas compiten, la restricción de Postgres rechaza a la segunda y el bot ofrece otras opciones.
5. **Cancelar y reagendar:** solo el propio cliente; reagendar es una transacción (libera y reserva).

---

## 11. Cola (ARQ)

| Tarea | Función |
|---|---|
| `process_conversation` | Agrupa mensajes pendientes, arma contexto, llama al LLM. |
| `send_reply` | Envía con retraso y presencia, idempotente. |
| `notify_owner` | Avisos de traspaso a las consolas activas. |
| `summarize_customer` | Actualiza `customers.summary`. |
| `cron: scan_reminders` (cada minuto) | Encola recordatorios desde `appointments.reminder_at`. |
| `cron: expire_holds` | `held → expired`. |
| `cron: recover_pending` | Reencola mensajes con `processed_at IS NULL` y salidas vencidas si Redis se perdió. |
| `cron: retention_cleanup`, `cron: backups` | Mantenimiento. |

Reglas: **Postgres primero, cola después**; lock por `(business_id, customer_id)` en Redis (si no se obtiene, el job se reencola); reintentos con *backoff* y tiempo límite; los recordatorios nacen de la base de datos (no de jobs a días vista) para sobrevivir a reinicios y reagendamientos.

---

## 12. Despliegue (Docker Compose)

Mismo `docker-compose.yml` en WSL y VPS. **Verifica en la documentación de Evolution API los nombres de variables y la versión; fija versiones, no uses `latest`.**

```yaml
services:
  caddy:
    image: caddy:2
    profiles: ["production"]
    ports: ["80:80", "443:443"]
    volumes: [./Caddyfile:/etc/caddy/Caddyfile, caddy_data:/data]
    depends_on: [backend, evolution-api]
    restart: unless-stopped

  postgres:
    image: postgres:16
    environment:
      POSTGRES_USER: postgres
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      APP_DB_PASSWORD: ${APP_DB_PASSWORD}
      EVOLUTION_DB_PASSWORD: ${EVOLUTION_DB_PASSWORD}
    volumes: [pg_data:/var/lib/postgresql/data, ./WTM-DB:/docker-entrypoint-initdb.d:ro]
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U postgres"]
      interval: 10s
      retries: 5
    restart: unless-stopped

  redis-evolution:
    image: redis:7-alpine
    restart: unless-stopped

  redis-queue:
    image: redis:7-alpine
    command: ["redis-server", "--appendonly", "yes", "--maxmemory-policy", "noeviction"]
    volumes: [redis_queue_data:/data]
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 10s
      retries: 5
    restart: unless-stopped

  evolution-api:
    image: evoapicloud/evolution-api:v2.3.7      # fijar versión
    environment:
      AUTHENTICATION_API_KEY: ${EVOLUTION_API_KEY}
      DATABASE_PROVIDER: postgresql
      DATABASE_CONNECTION_URI: postgresql://evolution:${EVOLUTION_DB_PASSWORD}@postgres:5432/evolution
      CACHE_REDIS_ENABLED: "true"
      CACHE_REDIS_URI: redis://redis-evolution:6379/6
    depends_on:
      postgres: { condition: service_healthy }
      redis-evolution: { condition: service_started }
    restart: unless-stopped

  backend:
    build: ./WTM-Back
    command: uvicorn src.main:app --host 0.0.0.0 --port 3000
    env_file: .env
    depends_on:
      postgres: { condition: service_healthy }
      redis-queue: { condition: service_healthy }
    restart: unless-stopped

  worker:
    build: ./WTM-Back
    command: arq src.workers.settings.WorkerSettings
    env_file: .env
    depends_on:
      postgres: { condition: service_healthy }
      redis-queue: { condition: service_healthy }
    restart: unless-stopped

volumes: { pg_data: {}, redis_queue_data: {}, evolution_instances: {}, caddy_data: {} }
```

**Caddyfile**

```
api.tudominio.com {
    handle /webhook/*  { reverse_proxy backend:3000 }
    handle /admin/*    { reverse_proxy backend:3000 }
    handle /health     { reverse_proxy backend:3000 }
}
evo.tudominio.com {
    reverse_proxy evolution-api:8080
}
```

Los puertos 5432, 6379 y 8080 no se publican. Para pruebas, Evolution apunta su webhook a `http://backend:3000/webhook/{instance}` por la red interna.

---

## 13. Seguridad y aislamiento

- Solo Caddy expone puertos. Postgres, Redis y Evolution quedan en la red interna.
- Webhook con secreto compartido (por tenant) y verificación de instancia; API key en Evolution; `/admin` autenticado.
- Telegram: solo el `chat_id` autorizado del operador; secreto del webhook de Telegram.
- Credenciales distintas por base; secretos del canal cifrados.
- **Prompt injection:** el contenido del cliente es dato no confiable; el modelo solo actúa por herramientas con parámetros validados y límites por cliente.
- **Aislamiento multi-tenant:** `business_id` obligatorio en repositorios; pruebas automáticas de fuga entre negocios.
- Límite de gasto diario/mensual por tenant ante bucles o abuso (cuando existan topes).

---

## 14. Observabilidad, respaldos y operación

**Respaldos dependientes del número, no de la sesión**

- `pg_dump` diario de `app` y `evolution`.
- **Exportación lógica por tenant**: un archivo por `phone_number` y fecha (`backups/<phone_number>/<AAAA-MM-DD>.json.gz.enc`) con servicios, recursos, reglas, excepciones, clientes, citas, prompts y configuración. Si una sesión de Evolution se cae o se pierde, el tenant se restaura con su número y solo hay que volver a escanear el QR.
- Respaldo del volumen de Evolution (sesiones) como ayuda extra, sin depender de él.
- Todos los respaldos **cifrados** y enviados fuera del VPS; restauración probada periódicamente. Los respaldos por número también facilitan la eliminación de datos de un tenant (ver `Legal.md`).

**Recursos:** VPS de 4 GB recomendado (Evolution con varias instancias + Postgres + 2 Redis + backend + worker). Mide el consumo con 5 a 7 instancias activas.

**Observabilidad**

- `correlation_id` por mensaje, presente en el webhook, el job, las llamadas al LLM y el envío.
- Alerta cuando una instancia de Evolution se desconecta, cuando hay mensajes pendientes antiguos o envíos `failed`.
- `/health`, monitoreo externo y revisión semanal de `llm_usage`.

**Entornos:** WSL (desarrollo), **staging con número de pruebas** antes de producción, y producción. El canal tiene un adaptador falso y un simulador de conversaciones para probar agenda sin WhatsApp real.

---

## 15. Diferido a propósito (decidido, no olvidado)

| Tema | Estado |
|---|---|
| Planes de pago, precios y facturación | El esquema (`plans.features`, `max_*`, `business_addons`, `llm_usage`) está listo; hoy solo existe el plan `base` sin cobro. Ver `NEGOCIO.md`. |
| Baja de clientes (opt-out "BAJA") | Contemplado en el esquema (`customers.opted_out`); la funcionalidad se desarrolla más adelante. |
| Condición de carrera del traspaso (eco de mensajes del bot como `fromMe`) | Se resuelve al llegar a esa fase. Mitigación prevista: guardar el `wa_message_id` antes de enviar. |
| Mensajes del humano directo a Evolution (sin pasar por el backend) y su puente con Telegram | Por diseñar al desarrollar las consolas. El backend registrará los mensajes del humano vía el webhook para historial y pausa. |
| Chatwoot | Interfaz `HumanConsole` lista; no se despliega. |
| Segundo modelo (fallback) | Implementado pero apagado; pruebas con OpenRouter antes de producción. |
| Aplicación / chat de Telegram para revisar citas y configuración | Por definir (empezar con Telegram). |
| Coexistencia con la API oficial | Verificar compatibilidad con Evolution y con Meta antes de ofrecerla. |
| Panel web | Fase posterior; la administración inicial es por API y scripts. |
