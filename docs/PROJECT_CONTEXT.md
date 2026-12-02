# Contexto del proyecto

Debate Library es una aplicación React, TypeScript y Vite con Supabase. La prioridad es terminarla y hacer visibles los registros históricos de debates; el sync debe reflejar cambios de Google Sheets sin duplicar registros.

## Estado

- **IMPLEMENTED:** frontend con repositorio seleccionable `mock`/`supabase`; el repositorio Supabase consulta el modelo canónico público. Lector Google Sheets solo lectura, reconciliador puro y exportador local JSON para cuatro fuentes.
- **APPLIED:** solo puede afirmarse para el esquema remoto inicial según el estado registrado en `docs/staging-migration-preflight.md`; no se verificó la base remota en esta tarea.
- **PENDING:** flujo persistente de captura/sync, revisión y escritura canónica; confirmar qué migraciones están aplicadas y cargar registros históricos verificados.
- **PROPOSED:** usar staging privado con revisión explícita y luego importar debates y relaciones canónicas.
- **DEPRECATED:** no se identificó funcionalidad retirada verificable.

Lee [`ARCHITECTURE.md`](ARCHITECTURE.md), [`DATABASE.md`](DATABASE.md), [`SYNC.md`](SYNC.md), [`DATA_SOURCES.md`](DATA_SOURCES.md) o [`ROADMAP.md`](ROADMAP.md) según la tarea; no son necesarios todos para cada cambio.

Reglas: nunca modelar debates como `TrainingSession`; nunca incluir `service_role` en el navegador; retener valores crudos y procedencia; no construir frameworks genéricos sin necesidad concreta.
