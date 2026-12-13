# PLAN.md — Plan de implementación y desarrollo

**Versión:** 3.0
**Alcance:** plan técnico de construcción del sistema. No contiene precios, márgenes ni planes comerciales.
**Documentos relacionados:** `ARCHITECTURE.md` (cómo está construido), `DESIGN.md` (decisiones y reglas), `NEGOCIO.md` (modelo de servicio), `Legal.md`.

> **Etapa actual:** un solo plan (`base`) con WhatsApp por Evolution API y transcripción de audios habilitada para todos los negocios. No se implementan pagos, topes comerciales ni facturación.

---

## 1. Objetivo del MVP

Tener un sistema desplegable en WSL y staging que:

1. Reciba mensajes de WhatsApp por webhook de Evolution API.
2. Los persista, los agrupe y los procese en un worker.
3. Consulte al LLM con herramientas acotadas al negocio.
4. Resuelva la agenda de forma determinista en código.
5. Envíe respuestas con retraso natural y presencia "escribiendo".
6. Transcriba notas de voz.
7. Envíe recordatorios.
8. Permita el traspaso a una persona.
9. Mida el consumo de LLM y STT por negocio.

## 2. Estado de partida

| Elemento | Estado |
|---|---|
| `docker-compose.yml` con Postgres, 2 Redis, Evolution, backend, worker y Caddy | ✅ |
| `WTM-DB/` para crear las bases `app` y `evolution` | ✅ |
| `WTM-Back/Dockerfile`, `pyproject.toml`, `alembic.ini` | ✅ |
| Documentación de arquitectura, diseño, negocio y legal | ✅ |
| Código de aplicación (`WTM-Back/src`) | 🔲 Vacío |
| Migraciones Alembic | 🔲 Por crear |
| Pruebas | 🔲 Por crear |

El trabajo consiste en construir `WTM-Back/src` respetando la estructura de módulos de `ARCHITECTURE.md`.

## 3. Principios de implementación

1. **Construir por módulos en orden de dependencia.** No se empieza un módulo si sus dependencias no existen.
2. **Cada fase deja el sistema ejecutable.** Al final de cada fase, `docker compose up` debe levantar backend y worker, y `/health` debe responder.
3. **Postgres primero, cola después.** El webhook persiste y luego encola; nunca hace trabajo pesado.
4. **El LLM entiende, el código decide.** La agenda se resuelve en `booking`, no en el prompt.
5. **Sin lógica comercial en el código.** Los límites se leen de la configuración efectiva; hoy son nulos.
6. **Toda consulta filtra por `business_id`.** Se prueba el aislamiento entre negocios.
7. **Migraciones solo con Alembic.** Nada de cambios manuales al esquema.
8. **Un módulo no importa las tripas de otro.** Solo su fachada pública o un puerto declarado por el consumidor.

## 4. Orden de construcción

```
shared
  └─> tenancy
        └─> catalog
              └─> booking
                    └─> integrations (llm, channels, stt)
                          └─> conversations
                                └─> metering
                                      └─> workers + api
                                            └─> hardening
```

`integrations` no depende de módulos: implementa los puertos que los módulos declaran. Se puede construir en paralelo con `booking` una vez definidos los contratos.

## 5. Fases

### Fase 0 — Esqueleto ejecutable

**Objetivo:** que el proyecto arranque y tenga la base transversal.

- `src/shared/config/settings.py`: variables de entorno con Pydantic Settings.
- `src/shared/config/logging.py`: logging con `correlation_id`.
- `src/shared/db/engine.py`, `session.py`, `unit_of_work.py`, `base.py`, `metadata.py`.
- `src/shared/security/`: derivación del secreto de webhook y validación del token de admin.
- `src/shared/queue/`: pool de ARQ y helper de encolado.
- `src/shared/domain/`: errores base, reloj, timezone, ids, contexto de tenant.
- `src/main.py`: app FastAPI con `/health`.
- `src/workers/settings.py`: `WorkerSettings` mínimo.
- `src/composition.py`: contenedor de dependencias compartido por API y worker.
- `src/migrations/`: Alembic configurado con el agregador de metadata.
- `src/modules/__init__.py` y estructura vacía de módulos.

**Criterio de aceptación**

- `docker compose up -d --build` levanta backend y worker sin errores.
- `GET /health` responde 200.
- `alembic upgrade head` corre sin cambios pendientes.
- El worker arranca y queda a la espera de jobs.

### Fase 1 — Tenancy y catálogo

**Objetivo:** resolver el negocio y cargar su configuración y su catálogo.

- Modelos y repositorios de `plans`, `businesses`, `business_settings`, `business_addons`.
- Migración inicial del esquema de tenancy.
- `resolve_by_instance`, `resolve_by_phone_number_id`, `effective_config`, `check_status`, `plan_limits`.
- Seed del plan `base`: Evolution, audios, recordatorios, traspaso, resumen, sin topes y sin precio.
- `scripts/seed_plans.py` y `scripts/create_business.py` adaptados al plan `base`.
- Endpoints de administración: negocios, settings y addons.

- Modelos y repositorios de `services`, `resources`, `resource_services`, `availability_rules`, `schedule_exceptions`.
- CRUD de catálogo y excepciones.
- Validación de solapamiento de reglas semanales y de excepciones.

**Criterio de aceptación**

- Un webhook de una instancia desconocida se rechaza.
- Un negocio con instancia válida resuelve su configuración efectiva.
- El plan `base` se crea una sola vez y es idempotente.
- Se pueden crear servicios, recursos, reglas y excepciones por API.

### Fase 2 — Booking

**Objetivo:** agenda determinista y sin doble reserva.

- Modelo y repositorio de `appointments`.
- Migración con `btree_gist` y la restricción `EXCLUDE` por recurso.
- `check_availability`: reglas semanales − excepciones + aperturas extra − citas activas + `buffer_min`.
- `hold_slot`, `book_appointment`, `cancel_appointment`, `reschedule_appointment`.
- `expire_holds` y expiración dentro de la transacción de reserva.
- Cálculo de `reminder_at` según la configuración del negocio.
- Zonas horarias: UTC en base, conversión con `businesses.timezone`.

**Criterio de aceptación**

- Dos reservas simultáneas del mismo recurso y horario: la segunda es rechazada por Postgres.
- Un hold vencido no bloquea el hueco.
- Reagendar libera y reserva en una sola transacción.
- Los huecos respetan duración, buffer y excepciones.

### Fase 3 — Conversaciones e integraciones

**Objetivo:** conversación de punta a punta con canal falso y con Evolution.

- Adaptador de canal falso (`integrations/channels/fake.py`) para pruebas y simulador.
- Adaptador de Evolution (`integrations/channels/evolution.py`): envío, presencia y validación.
- Cliente LLM (`integrations/llm/`) con timeout, reintentos y registro de uso.
- `conversations.ingest_webhook`: validación, filtrado, deduplicación y persistencia.
- Bandejas `messages` y `outbound_messages`.
- Debounce y lock por `(business_id, customer_id)`.
- Constructor de contexto en `conversations`: prompt activo, ejemplos de voz, resumen, historial, servicios, hora local y excepciones.
- Bucle de tool calling con límite de iteraciones y validación de parámetros.
- `send_reply`: transición atómica `pending → sending`, chequeo de pausa y mensajes nuevos, presencia y envío.
- Endpoints `/webhook/{instance}` y `/admin/*`.

**Criterio de aceptación**

- Un mensaje entrante se persiste una sola vez aunque el webhook llegue duplicado.
- Una ráfaga de mensajes se procesa junta.
- El LLM solo puede actuar por las herramientas expuestas.
- Una respuesta enviada no se duplica si el job se reintenta.
- El flujo completo funciona con el canal falso sin WhatsApp real.

### Fase 4 — Audio, traspaso y medición

**Objetivo:** completar las funciones incluidas en el plan base.

- `integrations/stt/` y paso de transcripción en el pipeline.
- Se guarda la transcripción y se descarta el audio.
- Si la transcripción falla, respuesta de cortesía y traspaso.
- Reglas deterministas de traspaso y `request_human` del LLM.
- `bot_paused` y `paused_until`.
- `handoffs` y aviso por consolas activas (app de WhatsApp y Telegram).
- `notify_owner` y `summarize_customer`.
- `metering.record` en cada llamada de chat, resumen y STT.
- `check_quota` con límites nulos en la etapa actual.

**Criterio de aceptación**

- Un audio se transcribe y la conversación continúa con el texto.
- El audio no queda almacenado.
- Un traspaso pausa el bot y avisa a la consola configurada.
- Cada llamada al LLM y al STT queda registrada en `llm_usage`.

### Fase 5 — Hardening

**Objetivo:** que el sistema resista reinicios, pérdida de Redis y errores de terceros.

- `cron: scan_reminders`, `expire_holds`, `recover_pending`.
- Reintentos con backoff y timeouts en LLM y Evolution.
- Mensaje de contingencia si el LLM falla.
- Cola de fallidos revisable.
- `correlation_id` en webhook, job, LLM y envío.
- Alertas de instancia desconectada, mensajes pendientes antiguos y envíos `failed`.
- Respaldos cifrados por número y `pg_dump` diario.
- Retención y limpieza programada.
- Pruebas de aislamiento entre negocios.

**Criterio de aceptación**

- Si se borra Redis, `recover_pending` reencola lo pendiente desde Postgres.
- Un fallo de Evolution deja el envío en `failed` y avisa al operador.
- Las pruebas de aislamiento fallan si una consulta omite `business_id`.
- Un respaldo se restaura en un entorno limpio.

### Fase 6 — Staging y producción

**Objetivo:** operar con negocios reales.

- Número de pruebas dedicado y staging aprobado.
- Caddy con HTTPS y dominios.
- Secretos reales y `APP_ENV=production`.
- Respaldos fuera del VPS y restauración probada.
- Monitoreo externo de `/health`.
- Checklist legal de `Legal.md` antes del primer cliente.

**Criterio de aceptación**

- Una conversación real agenda, recuerda, transcribe y escala.
- Un negocio se restaura por número sin depender de la sesión de WhatsApp.
- El checklist legal está completo y firmado.

## 6. Entregables por fase

| Fase | Entregable principal | Demo |
|---|---|---|
| 0 | Esqueleto con `/health` y worker | `docker compose up` + health |
| 1 | Tenancy y catálogo | Alta de negocio y servicios por API |
| 2 | Agenda | Reserva, cancelación y reagendamiento |
| 3 | Conversación | Chat de punta a punta con canal falso |
| 4 | Audio y traspaso | Audio transcrito y pausa por traspaso |
| 5 | Resiliencia | Recuperación tras perder Redis |
| 6 | Operación | Negocio real en staging |

## 7. Definition of Done

Una tarea se considera terminada cuando:

- El código respeta la dirección de dependencias de `ARCHITECTURE.md`.
- Toda consulta filtra por `business_id`.
- Hay migración Alembic si cambió el esquema.
- Hay pruebas unitarias del dominio y de integración del repositorio.
- Los errores esperados tienen respuesta definida (no `500` genérico).
- No se registran secretos ni datos personales en logs.
- La documentación afectada se actualizó.

## 8. Pruebas

| Nivel | Qué cubre |
|---|---|
| Unitarias | Reglas de dominio: huecos, buffers, expiración de holds, configuración efectiva, reglas de traspaso. |
| Integración | Repositorios, restricciones de Postgres, migraciones, aislamiento por `business_id`. |
| Contrato | Adaptadores contra sus puertos: canal falso, LLM simulado, STT simulado. |
| End-to-end | Webhook → worker → respuesta, con canal falso. |

Prioridades: idempotencia de webhook y de envío, doble reserva, zonas horarias, reservas provisionales, aislamiento entre negocios, herramientas con parámetros inválidos, ráfagas, duplicados y mensajes tardíos.

## 9. Riesgos técnicos

| Riesgo | Mitigación |
|---|---|
| Doble reserva por concurrencia | Restricción `EXCLUDE` en Postgres y expiración en la misma transacción. |
| Pérdida de Redis | Postgres como fuente de verdad y cron de recuperación. |
| Webhooks duplicados o tardíos | `UNIQUE (business_id, wa_message_id)` y `stale_message_max_age_min`. |
| Respuestas duplicadas | Transición atómica `pending → sending`. |
| Alucinaciones de precios u horarios | Datos solo desde la base y herramientas con parámetros validados. |
| Costo de tokens | Resumen, ventana corta y medición por negocio. |
| Fallo de Evolution | Reintentos, estado `failed` y alerta al operador. |
| Cambios de versión de terceros | Versiones fijas y staging. |

## 10. Decisiones pendientes

- [ ] Ventana de debounce y tamaño del historial.
- [ ] `stale_message_max_age_min` definitivo.
- [ ] Modelo y proveedor de LLM definitivos.
- [ ] Proveedor de STT.
- [ ] Política de retención final (6 o 12 meses).
- [ ] Alcance del panel o de la administración por Telegram.
- [ ] Definición exacta de "conversación" (para cuando existan topes).

## 11. Fuera de alcance de este plan

- Planes de pago, precios, márgenes y facturación.
- Pasarela de pago y estados de cobro.
- Panel web.
- API oficial de WhatsApp y coexistencia.
- Chatwoot.
- Baja de clientes ("BAJA").
- Respuesta bidireccional desde Telegram.

Estos temas están documentados en `NEGOCIO.md` y `Legal.md`, y el esquema queda preparado para incorporarlos sin rediseño.
