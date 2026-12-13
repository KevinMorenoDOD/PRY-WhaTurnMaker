# NEGOCIO.md — Modelo de servicio y operación

**Versión:** 1.0
**Alcance:** describe el producto como servicio: a quién sirve, qué incluye, cómo se opera y qué se mide.
**No describe** arquitectura ni implementación; para eso están `ARCHITECTURE.md`, `DESIGN.md` y `PLAN.md`.

> **Etapa actual:** un solo plan, sin cobro. Todos los negocios reciben WhatsApp por Evolution API y transcripción de audios. El esquema de datos queda preparado para introducir planes de pago más adelante sin rediseñar el sistema.

---

## 1. Qué es el producto

Un asistente virtual que atiende por WhatsApp a negocios que agendan citas. Un solo despliegue atiende a varios negocios (multi-tenant); cada negocio tiene su propio número, catálogo, horarios, recursos y estilo de comunicación.

El asistente:

- Responde preguntas del negocio usando solo la información cargada en la base de datos.
- Agenda, cancela y reagenda citas.
- Envía recordatorios.
- Transcribe notas de voz y responde sobre la transcripción.
- Escala a una persona cuando detecta un caso que no debe resolver.
- Se presenta como asistente virtual y responde con honestidad si le preguntan si es un bot.

## 2. A quién sirve

| Segmento | Encaja | Notas |
|---|---|---|
| Barberías, peluquerías, estudios de uñas | Sí | Primera vertical; agenda simple, uno o varios recursos. |
| Consultorios, odontología, estética | Sí, con cuidado | Pueden manejar datos sensibles; requiere asesoría legal antes de ofrecer. |
| Talleres, servicios técnicos, clases | Sí | Agenda por recurso y duración variable. |
| Negocios sin agenda | No | El producto está diseñado alrededor de citas y recursos reservables. |

**Requisitos del cliente:** número de WhatsApp dedicado, catálogo de servicios, horarios y una persona disponible para recibir los traspasos.

## 3. Alcance funcional de la etapa actual

| Función | Estado | Detalle |
|---|---|---|
| WhatsApp por Evolution API (QR) | ✅ Incluido | Una instancia por negocio. |
| Notas de voz | ✅ Incluido | Se transcribe y se descarta el audio. |
| Agenda con servicios, recursos y horarios | ✅ Incluido | Editable por el negocio. |
| Excepciones de agenda | ✅ Incluido | Festivos, vacaciones, bloqueos y aperturas extra. |
| Recordatorios | ✅ Incluido | Configurables por negocio. |
| Traspaso a humano | ✅ Incluido | App de WhatsApp del negocio y avisos por Telegram. |
| Resumen de cliente | ✅ Incluido | Memoria corta por conversación. |
| Medición de consumo | ✅ Incluido | Tokens, costo y segundos de audio por negocio. |
| API oficial de WhatsApp / coexistencia | 🔲 Diferido | El canal está desacoplado para incorporarla después. |
| Chatwoot | 🔲 Diferido | Módulo previsto, no desplegado. |
| Panel web | 🔲 Diferido | La administración inicial es por API y scripts. |
| Baja de clientes ("BAJA") | 🔲 Diferido | El campo `opted_out` ya existe en el esquema. |

## 4. Modelo de servicio: un solo plan

En esta etapa **no hay planes de pago, ni prueba gratuita, ni facturación**. Todos los negocios usan el mismo plan base.

| Aspecto | Definición actual |
|---|---|
| Identificador del plan | `base` |
| Precio | Sin cobro (`price_usd` nulo) |
| Canal | Evolution API por QR |
| Audios | Habilitados |
| Recordatorios | Habilitados |
| Traspaso a humano | Habilitado |
| Resumen de cliente | Habilitado |
| Topes de uso | Sin límite (`max_*` nulo) |
| Recursos por negocio | Sin límite |

`businesses.status` sigue existiendo para operación (`active`, `suspended`, etc.), pero **no se usa para cobro**. Un negocio puede suspenderse por decisión operativa, no por falta de pago.

La tabla `business_addons` se conserva para granularidad futura. En la etapa actual, la transcripción de voz está habilitada por el plan y no requiere activación manual.

## 5. Preparado para planes de pago

El sistema queda listo para introducir tarifas **sin cambios de arquitectura**:

| Pieza | Para qué sirve |
|---|---|
| `plans.features` (jsonb) | Activar o desactivar funciones por plan. |
| `plans.max_*` | Topes de conversaciones, gasto de LLM y recursos. |
| `business_settings.config` | Ajustes por negocio que sobrescriben el plan. |
| `business_addons` | Complementos cobrables (voz, recursos extra). |
| `llm_usage` | Medir consumo real por negocio antes de fijar precios. |
| `businesses.plan_id` | Asignar cada negocio a un plan. |

**Regla de implementación:** ningún módulo debe asumir "todo es ilimitado". La lógica debe leer siempre la configuración efectiva (`defaults ← plans.features ← business_settings.config`) y respetar los topes cuando existan. Hoy los topes son nulos; mañana pueden tener valor sin tocar el código.

Para introducir planes de pago más adelante:

1. Insertar las filas nuevas en `plans` con sus `features` y topes.
2. Asignar `businesses.plan_id` según corresponda.
3. Definir qué ocurre al llegar al tope (degradar, avisar o cobrar).
4. Conectar la pasarela de pago y los estados `past_due` / `suspended`.

## 6. Costos operativos (estimación)

> Cifras orientativas. Reemplázalas con datos reales de `llm_usage` y con las tarifas vigentes de cada proveedor.

**Supuestos por negocio:** ~8 clientes/día, ~20 respuestas del bot por cliente (≈4.800/mes), ~3.000 tokens de entrada y ~200 de salida por respuesta.

| Concepto | Estimación mensual |
|---|---|
| LLM | ~2–6 USD por negocio |
| Transcripción de voz | Por consumo; medir con `llm_usage` (`kind = 'stt'`) |
| Infraestructura compartida (VPS, respaldos) | ~10–25 USD en total para 5–7 negocios |
| WhatsApp (Evolution por QR) | Sin tarifa de Meta; costo incluido en el VPS |
| WhatsApp API oficial | Tarifa vigente de Meta; por definir |

El costo variable principal es el LLM. La mitigación es medir, resumir el historial y fijar topes cuando existan planes.

## 7. Onboarding de un negocio

1. Recolectar datos del negocio: nombre, zona horaria, número dedicado.
2. Firmar el contrato de servicio y el anexo de transmisión de datos.
3. Cargar servicios, recursos, horarios y excepciones.
4. Configurar el tono y los ejemplos de voz del asistente.
5. Crear la instancia en Evolution API y vincular el número por QR.
6. Configurar las consolas de traspaso (app de WhatsApp y, si aplica, Telegram).
7. Ejecutar la prueba en staging: consulta, reserva, cancelación, reagendamiento, audio y traspaso.
8. Entregar la guía de uso y el cartel con QR y aviso de datos.

## 8. Indicadores de operación

- Conversaciones atendidas y costo de LLM/STT por negocio.
- Porcentaje de conversaciones que terminan en cita confirmada.
- Tasa de traspaso a humano y motivos (`handoffs`).
- Citas confirmadas, canceladas y no-show.
- Efectividad de los recordatorios.
- Errores del LLM, mensajes `failed` y desconexiones de instancias.
- Uso de audios y su costo.
- Margen real por negocio (cuando exista precio).

## 9. Riesgos comerciales

| Riesgo | Impacto | Mitigación |
|---|---|---|
| Bloqueo del número por usar Evolution (no oficial) | Alto | Aceptación escrita del cliente, número dedicado, canal desacoplado y migración prevista a API oficial. |
| Costo de LLM o STT crece | Medio | Medición por negocio, resumen de historial y topes cuando existan planes. |
| Dependencia de proveedores (LLM, Evolution, STT) | Medio | Versiones fijas, pruebas en staging y adaptadores desacoplados. |
| Licencias de Evolution API y dependencias | Bajo/Medio | Revisión antes de comercializar. |
| Percepción de engaño | Medio | El asistente se declara virtual y responde con honestidad. |

## 10. Aspectos legales

El negocio es **Responsable** de los datos y el proveedor del servicio es **Encargado**. Antes de vender se necesita:

- Contrato de servicio y anexo de transmisión de datos.
- Cartel con QR y aviso de tratamiento en el primer contacto.
- Lista versionada de subencargados (LLM, OpenRouter, STT, Telegram, hosting).
- Política de retención, respaldos y eliminación por negocio.
- Aceptación escrita del riesgo del canal QR.

El detalle está en `Legal.md`. Este documento no es asesoría legal.

## 11. Decisiones pendientes

- [ ] Precio, moneda y empaquetado (cuando se decida cobrar).
- [ ] Definición exacta de "conversación" para futuros topes.
- [ ] Qué ocurre al llegar al tope: degradar, avisar o cobrar excedente.
- [ ] Cobro del complemento de voz y de los costos de Meta.
- [ ] Pasarela de pago y facturación electrónica.
- [ ] Periodo de prueba y política de reembolsos.
- [ ] Segmentos sensibles (salud, menores) y asesoría específica.

## 12. Hoja de ruta comercial

1. **Etapa actual:** plan único, sin cobro, operación con pocos negocios y medición de consumo.
2. **Primeros clientes:** cobro manual si se decide, con facturación electrónica y contrato firmado.
3. **Planes:** introducir tarifas usando `plans`, `business_settings` y `llm_usage` como fuente de datos.
4. **Escala:** cobro recurrente, panel web, API oficial y evaluación de Chatwoot.
