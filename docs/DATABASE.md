# Base de datos

## Esquema comprobable en el repositorio

- **IMPLEMENTED en migración local inicial:** `supabase/migrations/20261130003919_initial_schema.sql` define `debates`, `debate_formats`, `debate_sides`, `speaking_positions`, `persons`, `participations`, `adjudications`, `debate_outcomes` y tablas staging legacy (`sources`, `sync_runs`, `source_records`, `staged_records`). El script concede lectura pública solo al conjunto canónico y deniega acceso público a staging.
- **PROPOSED / PENDING de aplicación:** `20261130120000_staging_versions_and_source_gids.sql` agrega presencia, versiones inmutables y tarjetas de revisión; `20261201143000_staging_capture_reconciliation_authorizations.sql` agrega captura, reconciliación, identidades y autorizaciones. Ambas existen en el árbol local; no se confirma aquí que estén aplicadas.
- **APPLIED:** el preflight documenta la migración inicial como esquema base, pero el estado remoto actual y la aplicación de las dos migraciones posteriores no fueron verificados.
- **DEPRECATED:** no se confirmó ninguna tabla o modelo retirado.

Para que el frontend muestre un debate se requieren al menos `debates.format_id`, fecha, moción y opcionalmente slide/idioma/video; participaciones enlazan persona y speaking position; adjudicaciones enlazan persona y rol; resultados viven en `debate_outcomes`. Ver `src/services/supabaseDebateRepository.ts` para columnas consultadas.

No ejecutar SQL ni inferir estado remoto desde archivos de migración. El staging no debe exponerse a `anon`/`authenticated`.
