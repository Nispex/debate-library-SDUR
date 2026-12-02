# Arquitectura

- **IMPLEMENTED — frontend:** `src/pages/` consume `useLibraryData`; `src/services/debateRepository.ts` selecciona mock o Supabase. `src/services/supabaseDebateRepository.ts` lee tablas canónicas públicas y `supabaseTransforms.ts` las mapea al dominio React.
- **IMPLEMENTED — captura local:** `staging/google_sheets_reader.py` valida metadata, GID, rango, cabeceras y tipos; `staging/reconcile.py` valida snapshots y compara ocurrencias sin acceso a red/DB. `scripts/export_google_sheets.py` exporta JSON local atómicamente.
- **PENDING:** no existe en `src/` ni `staging/` un repositorio que persista snapshots, gestione revisión o importe al modelo canónico.
- **PROPOSED:** CLI local de mínimo privilegio para staging privado; frontend sigue leyendo solo el modelo canónico.
- **APPLIED:** no confirmado para migraciones de staging. Consultar [`DATABASE.md`](DATABASE.md).

No enviar credenciales privilegiadas al cliente. La configuración frontend usa `VITE_SUPABASE_URL` y clave pública anon/publishable (`src/lib/supabase.ts`, `.env.example`).
