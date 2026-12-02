# Hoja de ruta

Prioridad: terminar Debate Library y hacer visibles debates históricos reales en el frontend; el sync debe actualizar cambios sin duplicar ocurrencias.

1. **PENDING — determinar despliegue:** verificar de forma autorizada qué migraciones staging están aplicadas y revisar preflight antes de cualquier operación remota.
2. **PENDING — captura persistente:** conectar el lector y reconciliador existentes a las tablas staging si el esquema está listo; conservar valores originales, hashes y procedencia. No marcar ausencias ante captura incompleta.
3. **PENDING — interpretación:** revisar filas y separar debates de clases, partes de grabación y anotaciones; decidir análisis de fecha/idioma, identidad de personas, roles/resultados y modelo para varias grabaciones.
4. **PENDING — importación:** implementar una acción explícita y auditada que cree debates, participaciones, resultados/adjudicaciones canónicas sin duplicar; conservar el enlace de procedencia.
5. **PENDING — visibilidad:** validar el repositorio público Supabase y mostrar esos registros reales en `Explore`/`Home`.

- **IMPLEMENTED:** frontend para modelo canónico y herramientas locales de lectura, comparación y exportación.
- **PROPOSED:** staging privado y revisión antes de importación.
- **APPLIED:** migraciones staging no confirmadas; comprobar `docs/DATABASE.md`.
- **DEPRECATED:** no hay hitos retirados confirmados.

Decisiones previas a importación: definición de debate frente a clase/grabación; mapeo de posiciones y equipos; formato de nombres/personas y adjudicadores; conversión de fechas/idiomas; tratamiento de múltiples URLs; reglas de duplicados y vínculo con canonical existente.
