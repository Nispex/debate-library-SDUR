# Instrucciones para agentes

Antes de una tarea, lee [`docs/PROJECT_CONTEXT.md`](docs/PROJECT_CONTEXT.md) y solo los documentos de `docs/` relevantes al área. Inspecciona archivos concretos cuando haga falta; evita escanear el repositorio completo repetidamente.

Prioridad vigente: terminar Debate Library y mostrar debates históricos reales en el frontend. El sync debe detectar cambios sin duplicar ocurrencias.

Restricciones: no introducir `TrainingSession`; nunca exponer `service_role` en frontend; conservar celdas crudas y procedencia; no priorizar frameworks genéricos ni refactors amplios. Distingue siempre IMPLEMENTED (en el código local), APPLIED (confirmado en Supabase), PROPOSED (diseñado), PENDING (no realizado/verificado) y DEPRECATED (retirado).

No ejecutes migraciones ni modifiques datos sin autorización explícita. Mantén documentación breve y actualízala cuando un cambio altere arquitectura, esquema o sync.
