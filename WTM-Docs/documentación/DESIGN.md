# DESIGN.md — Decisiones y reglas del sistema

**Versión:** 3.0
**Alcance:** decisiones técnicas, invariantes y reglas de comportamiento del sistema.
**Documentos relacionados:** `ARCHITECTURE.md` (estructura), `PLAN.md` (implementación), `NEGOCIO.md` (modelo de servicio), `Legal.md`.

> Este documento responde **qué se decidió, por qué y qué reglas debe cumplir el sistema**. No contiene precios, planes comerciales ni márgenes.

---

## 1. Decisiones de arquitectura (ADR)

| # | Decisión | Motivo |
|---|---|---|
| D1 | **PostgreSQL desde el inicio** | Evolution ya requiere base relacional; concurrencia y restricciones avanzadas (`EXCLUDE`). |
| D2 | **Una instancia de Postgres, dos bases** (`evolution`, `app`) | Aislamiento de datos y credenciales con un solo servicio. |
| D3 | **Multi-tenant por `business_id`**, una instancia de Evolution por tenant | Un despliegue sirve a muchos negocios. El tenant se identifica por instancia (o `phone_number_id` en API oficial). |
| D4 | **Llave estable = `business_id` / número**, no la sesión | La sesión de WhatsApp puede caer en cualquier momento; los datos y respaldos no deben depender de ella. |
| D5 | **Backend FastAPI + worker ARQ** | Menor RAM que Java; async; trabajos diferidos (debounce, retraso de envío, recordatorios). |
| D6 | **Dos Redis**: caché de Evolution y cola (AOF, `noeviction`) | Evita que la expulsión de memoria borre trabajos. |
| D7 | **Bandeja de entrada y de salida en Postgres** (`messages`, `outbound_messages`) | Durabilidad e idempotencia; Redis solo transporta IDs. |
| D8 | **El LLM entiende, el código decide** | Los turnos, precios y reglas los resuelve código determinista. |
| D9 | **Catálogo y agenda editables por tenant** (`services`, `resources`, `schedule_exceptions`) | Cada negocio es distinto y cambia a diario. Diseño genérico para cualquier vertical de citas. |
| D10 | **Configuración en BD con un plan base** (`plans` + `business_settings` + `business_addons`) | Todo activable por configuración sin redespliegues. Hoy un solo plan; el esquema soporta más. |
| D11 | **Canal y consolas desacoplados por puertos** (`channels/`, `consoles/`) | QR hoy, API oficial mañana; app de WhatsApp, Telegram y Chatwoot intercambiables. |
| D12 | **Prompts versionados en BD** (`prompt_versions`) | Rollback y trazabilidad; el prompt activo se asigna por tenant. |
| D13 | **Voz habilitada por el plan base**, con `business_addons` listo | Todos los tenants reciben transcripción; la tabla permite granularidad futura. |
| D14 | **Respaldos por número de recepción** | Restaurar un tenant sin depender de la sesión. |
| D15 | **Caddy como único punto expuesto** | HTTPS automático y superficie mínima. |
| D16 | **LLM por OpenRouter en pruebas**; segundo modelo implementado pero apagado | Flexibilidad para comparar modelos antes de producción. |
| D17 | **Monolito modular con forma hexagonal** | Separa dominio, aplicación, infraestructura e interfaces sin costo operativo de microservicios. |
| D18 | **Puertos con `typing.Protocol`** | Contratos estructurales, testeables y sin herencia obligatoria. |
| D19 | **Misma imagen para backend y worker** | Un solo código, un solo release; dos procesos con distinto entrypoint. |

---

## 2. Principios de diseño

1. **El LLM redacta y entiende; el código decide.** Disponibilidad, validaciones y escrituras son deterministas. El modelo nunca escribe SQL ni inventa horarios o precios.
2. **La base de datos es la última defensa.** No-solapamiento de citas y unicidad de mensajes se garantizan con restricciones.
3. **Todo evento puede llegar repetido, tarde o desordenado.** Idempotencia en entrada y salida.
4. **Persistir primero, encolar después.** Si Redis se pierde, se recupera desde Postgres.
5. **Medir antes de decidir.** Cada llamada al LLM (y a STT) se registra por tenant.
6. **Trato cercano, pero honesto.** El asistente puede sonar como el negocio, sin fingir ser una persona (ver sección 8).
7. **Si el bot duda, escala a un humano.**
8. **Genérico por diseño.** El modelo habla de *tenant, recurso, servicio y cita*.
9. **Un módulo, un dueño de datos.** Nadie lee tablas ajenas por la puerta de atrás.

---

## 3. Límites y contratos entre módulos

### 3.1 Propiedad

| Módulo | Dueño de | No hace |
|---|---|---|
| `tenancy` | `plans`, `businesses`, `business_settings`, `business_addons` | Agenda, mensajes, LLM. |
| `catalog` | `services`, `resources`, `resource_services`, `availability_rules`, `schedule_exceptions` | Calcular huecos ni crear citas. |
| `booking` | `appointments` | Enviar mensajes ni avisar. |
| `conversations` | `customers`, `messages`, `outbound_messages`, `handoffs`, `prompt_versions` | Calcular huecos ni escribir citas. |
| `metering` | `llm_usage` | Decidir degradación o pausa. |
| `shared` | `audit_log` e infraestructura | Lógica de negocio. |
| `integrations` | Nada | Reglas de negocio. |

### 3.2 Contrato público

Cada módulo expone en `modules/<m>/__init__.py` o `api.py` solo:

- Casos de uso (funciones o clases invocables).
- DTOs de entrada y salida.
- Errores de negocio del módulo.

**Prohibido** importar `modules.<otro>.infrastructure`, `modules.<otro>.domain` o sus repositorios.

### 3.3 Cómo se consume otro módulo

El consumidor declara el contrato que necesita en su `application/ports.py` y la composición inyecta la fachada del proveedor.

```python
# modules/booking/application/ports.py
from typing import Protocol

class CatalogReader(Protocol):
    async def weekly_rules(self, resource_id: str) -> list[dict]: ...
    async def exceptions(self, business_id: str, start, end) -> list[dict]: ...
```

```python
# src/composition.py
booking = build_booking(catalog=CatalogFacade(session))
```

Así `booking` se prueba con un catálogo falso y no depende del módulo real.

### 3.4 Reglas de dependencia

1. `api/workers → application → domain`.
2. `infrastructure` implementa `application/ports`; nunca al revés.
3. `domain` no importa SQLAlchemy, FastAPI, Redis ni HTTP.
4. `integrations` no importa módulos; satisface los `Protocol` de forma estructural.
5. `shared` no importa módulos.
6. Sin imports cruzados internos entre módulos.

### 3.5 Transacciones y composición

- **Transacción = caso de uso.** El `UnitOfWork` se abre y se cierra en la capa de aplicación.
- **Repositorios no abren transacciones.** Reciben la sesión o unidad de trabajo.
- **Composición explícita** en `src/composition.py`; ni la API ni el worker construyen dependencias a mano.
- **Un caso de uso puede llamar a varios repositorios del mismo módulo**, pero no a repositorios de otro.

### 3.6 Síncrono vs eventos

| Flujo | Modo | Motivo |
|---|---|---|
| Reservar, confirmar, cancelar, reagendar | Síncrono | Necesita respuesta inmediata y transacción única. |
| Enviar respuesta | Síncrono dentro del job | Debe respetar pausa y orden. |
| Notificar al operador | Job en cola | No bloquea la conversación. |
| Resumen del cliente | Job en cola | Costo de LLM y no crítico. |
| Medición de consumo | Síncrono o job | No debe perderse; se registra en la misma operación cuando es posible. |
| Recordatorios | Cron desde la BD | Sobrevive a reinicios y reagendamientos. |

---

## 4. Aislamiento multi-tenant

- `business_id` es **parámetro obligatorio** en toda firma de repositorio.
- No hay contexto global mutable; el tenant viaja explícito en el caso de uso.
- Toda tabla de negocio lleva `business_id` y las consultas lo filtran.
- Pruebas automáticas intentan leer datos de otro tenant y deben fallar.
- Opcionalmente, *Row Level Security* en Postgres como refuerzo.

---

## 5. Pipeline de mensajes

### 5.1 Entrada

- **Validación:** secreto del webhook y coincidencia de instancia (URL vs. payload).
- **Filtrado:** ignorar `fromMe` (salvo para detectar al humano), grupos, estados, reacciones y eventos no relevantes.
- **Idempotencia:** `UNIQUE (business_id, wa_message_id)`; si ya existe, se descarta.
- **Mensajes obsoletos:** si llegan tras una reconexión y superan `stale_message_max_age_min`, no se responden como nuevos (se registra y, según el caso, se avisa al operador).
- **Casos de borde:** mensajes editados o borrados, respuestas citadas, ráfagas y orden de llegada.

### 5.2 Debounce y orden por cliente

- Al llegar un mensaje se encola `process_conversation` con unos segundos de retraso; si llegan más, se difiere de nuevo y se procesan **juntos**.
- Lock en Redis por `(business_id, customer_id)`: una sola ejecución a la vez por cliente. Si no se obtiene, el job se reencola.

### 5.3 Chequeos previos (sin LLM)

Estado del tenant (`tenancy`), topes (`metering`), `bot_paused`, palabras de traspaso, antigüedad y tipo de mensaje.

### 5.4 Salida con retraso configurable

- El retraso busca naturalidad, no lentitud: **lectura** (2 a 6 s) + **escritura** proporcional al largo del texto (≈25 caracteres/segundo, con tope), con variación aleatoria y presencia "escribiendo…".
- Se descuenta lo que ya tardó el LLM: `espera = max(0, objetivo − transcurrido)`.
- Mensajes largos se parten en 2 o 3 con pausas cortas.
- No se usan esperas de minutos en el flujo de agenda: el cliente se impacienta y se cruzan mensajes. Si un negocio lo quiere, es configurable (`reply_delay`) y por defecto no se activa.
- Los mensajes del **humano no llevan retraso artificial**.
- **Salida idempotente:** `pending → sending` atómico; un reintento no duplica el envío. Si Evolution falla, reintenta con *backoff*; si no se recupera, queda `failed` y se avisa al operador.

### 5.5 Dos puntos de control de pausa

Antes de llamar al LLM y antes de enviar. Si el humano tomó la conversación entretanto, la respuesta se cancela.

---

## 6. Agenda y recordatorios

### 6.1 Asignación de turnos (determinista)

- **Recursos:** un tenant tiene uno o varios (profesionales, salas, puestos). La restricción anti-solapamiento es **por recurso**.
- **Huecos:** reglas semanales − excepciones (`closed`) + aperturas extra − citas activas; duración del servicio más `buffer_min`.
- **Reserva provisional** (`held`, ~10 minutos) al proponer un hueco; **confirmación explícita** del cliente antes de pasar a `confirmed`.
- Un cron expira las reservas vencidas; `booking` también las expira en la misma transacción antes de reservar.
- **Zonas horarias:** UTC en base, conversión con `businesses.timezone`; se inyecta fecha y hora actual local al prompt.
- **Autorización:** un cliente solo ve y modifica **sus** citas; el `customer_id` lo inyecta el backend.

### 6.2 Datos editables por el tenant

`services` (duración, precio, buffer, activo), `resources`, `availability_rules`, `schedule_exceptions` (festivos, vacaciones, bloqueos puntuales). Se editan desde la administración y cada cambio queda en `audit_log`. El LLM solo lee estos datos.

### 6.3 Herramientas expuestas al LLM

| Herramienta | Función |
|---|---|
| `list_services()` | Servicios activos con duración y precio. |
| `check_availability(service, date, resource?)` | Huecos libres calculados por código. |
| `hold_slot(service, resource, start)` | Reserva provisional. |
| `book_appointment(hold_id)` | Confirma tras aceptación explícita. |
| `cancel_appointment(id)` | Cancela una cita propia. |
| `reschedule_appointment(id, ...)` | Cambia la cita en una transacción. |
| `request_human(category, reason)` | Activa el traspaso. |

### 6.4 Recordatorios

- Se calculan al confirmar la cita (`reminder_at`, según `reminders.offsets_hours`) y los dispara un cron cada minuto desde la base de datos (sobreviven a reinicios y se ajustan al reagendar).
- La respuesta del cliente a un recordatorio ("sí confirmo", "cancelo") entra al flujo normal.
- Con **QR** no hay plantillas; con la **API oficial**, fuera de la ventana de 24 h se necesita plantilla aprobada y opt-in. Un recordatorio de una cita ya solicitada es distinto de la publicidad (ver `Legal.md`).

---

## 7. Voz del asistente y honestidad

- El asistente habla en primera persona con el **estilo del negocio** (ejemplos reales de mensajes en `prompt_versions` tipo `style_examples`) y puede tener nombre propio.
- El cartel con QR, el perfil y el aviso de datos indican que es un **asistente virtual**.
- **Regla firme:** si el cliente pregunta en serio si habla con una persona o con un bot, el asistente responde con honestidad (con naturalidad y ofreciendo pasar con una persona). Nunca afirma ser humano ni inventa una vida personal.
- Alcance limitado al negocio: no es un asistente de propósito general (también lo exigen los términos de WhatsApp Business).
- Prompts versionados: un único prompt activo por tenant y tipo; cambiar de versión es cambiar el registro activo. Se conserva el historial y un conjunto de conversaciones de referencia para detectar regresiones.

---

## 8. Traspaso a humano

### 8.1 Disparadores (en capas)

1. **Reglas deterministas:** palabras como "humano", "asesor", "persona", "queja", "reclamo".
2. **LLM** con `request_human(category, reason)`; categorías cerradas: `specific_advice`, `complaint`, `out_of_scope`, `urgent`, `explicit_request`.
3. **Salvaguardas en código:** dos o tres turnos sin resolver, o falta de información.
4. **Eco del humano:** un mensaje `fromMe` (o *echo* en coexistencia) que el backend no envió pausa el bot de ese cliente.

### 8.2 Qué ocurre

- El bot envía un mensaje breve y configurable (p. ej. *"Dame un momento 🙌"*, con variantes), marca `bot_paused`, registra el traspaso en `handoffs` y avisa por las **consolas activas**.
- Si nadie responde en `no_response_timeout_min`, el bot avisa al cliente de la demora (una sola vez). Fuera de horario indica que se verá a primera hora.
- Reanudación: vence `paused_until`, comando del operador o administración. El resumen incluye lo que habló el humano.

### 8.3 Consolas

| Consola | Estado |
|---|---|
| App de WhatsApp / WhatsApp Business del operador | Activa por defecto (eventos `fromMe`/*echo*). |
| Telegram | Opcional por tenant: solo avisos, o avisos + respuesta. |
| Chatwoot | Interfaz lista; **no se despliega**. |

Los mensajes del humano se envían **de inmediato** (sin retraso) por Evolution y el webhook alimenta el estado de pausa y el historial.

---

## 9. Notas de voz

- Habilitadas para todos los tenants en la etapa actual. `business_addons` permite desactivarlas por negocio en el futuro.
- Se transcribe y se guarda **la transcripción**; el archivo de audio se descarta tras procesarlo (minimización de datos).
- El consumo se registra en `llm_usage` (`kind = 'stt'`, `audio_seconds`).
- Si la transcripción falla, el bot responde con cortesía y ofrece texto o traspaso.

---

## 10. Seguridad

- Solo Caddy expone puertos. Postgres, Redis y Evolution quedan en la red interna.
- Webhook con secreto compartido (por tenant) y verificación de instancia; API key en Evolution; `/admin` autenticado.
- Telegram: solo el `chat_id` autorizado del operador; secreto del webhook de Telegram.
- Credenciales distintas por base; secretos del canal cifrados.
- **Prompt injection:** el contenido del cliente es dato no confiable; el modelo solo actúa por herramientas con parámetros validados y límites por cliente.
- **Aislamiento multi-tenant:** `business_id` obligatorio en repositorios; pruebas automáticas de fuga entre negocios.
- Límite de gasto diario/mensual por tenant ante bucles o abuso (cuando existan topes).

---

## 11. Resiliencia

- Reintentos con *backoff* y *timeouts* en LLM y Evolution.
- Modelo de respaldo: **implementado, apagado** por ahora.
- Mensaje de contingencia si el LLM falla y cola de fallidos revisable.
- Recuperación: cron que reencola mensajes sin `processed_at` y salidas vencidas.
- Alerta si una instancia de Evolution se desconecta; el tenant puede restaurarse por número desde su respaldo.
- **Idempotencia en tres puntos:** webhook (`wa_message_id`), job (`processed_at`), envío (`pending → sending`).

---

## 12. Pruebas

| Nivel | Qué cubre |
|---|---|
| Unitarias de dominio | Huecos, buffers, expiración de holds, configuración efectiva, reglas de traspaso, formato de respuesta. |
| Integración | Repositorios, restricciones de Postgres, migraciones, aislamiento por `business_id`. |
| Contrato | Adaptadores contra sus puertos: canal falso, LLM simulado, STT simulado. |
| End-to-end | Webhook → worker → respuesta, con canal falso. |

Prioridades: idempotencia de webhook y de envío, doble reserva, zonas horarias, reservas provisionales, aislamiento entre tenants, herramientas con parámetros inválidos, ráfagas, duplicados y mensajes tardíos.

**Simulador de conversaciones:** adaptador de canal falso + escenarios de agenda, cancelación, reagendamiento, traspaso, audio y fallos del LLM.

---

## 13. Riesgos técnicos

| Riesgo | Impacto | Mitigación |
|---|---|---|
| Doble reserva por concurrencia | Alto | Restricción `EXCLUDE` y expiración de holds en la misma transacción. |
| Pérdida de Redis | Medio | Postgres como fuente de verdad y cron de recuperación. |
| Webhooks duplicados o tardíos | Medio | `UNIQUE (business_id, wa_message_id)` y `stale_message_max_age_min`. |
| Respuestas duplicadas | Medio | Transición atómica `pending → sending`. |
| Alucinaciones (precios, horarios) | Medio | Datos solo desde BD; confirmación explícita; traspaso ante duda. |
| Prompt injection | Medio | Herramientas con parámetros validados y alcance acotado. |
| Costo de tokens/voz crece | Medio | Resumen + ventana corta; `llm_usage`; topes cuando existan. |
| Fallo de Evolution | Medio | Reintentos, estado `failed` y alerta. |
| Cambios de versión en Evolution/OpenRouter | Medio | Fijar versiones; probar en staging. |

---

## 14. Relación con el plan de implementación

El orden de construcción, las fases, los entregables y los criterios de aceptación están en `PLAN.md`. Este documento define las reglas que esas fases deben cumplir; si una implementación contradice una regla de aquí, se corrige la implementación, no la regla, salvo decisión explícita documentada.

---

## 15. Pendientes técnicos

- [ ] Ventana de debounce y tamaño del historial.
- [ ] `stale_message_max_age_min` definitivo.
- [ ] Proveedor y modelo de LLM definitivos.
- [ ] Proveedor de STT.
- [ ] Política de retención final (6 o 12 meses).
- [ ] Alcance de la administración por Telegram.
- [ ] Definición exacta de "conversación" para futuros topes.
