# Captura y sync

- **IMPLEMENTED:** `GoogleSheetsReader` usa alcance `spreadsheets.readonly`, valida GID/nombre, cabeceras y anchura, conserva cadenas, rellena celdas finales ausentes con `""`, y produce `Snapshot` completo en memoria. Cada `CapturedRow` tiene `source_row_number`, `values`, `content_hash` y `external_key` opcional (`staging/reconcile.py`).
- **IMPLEMENTED:** reconciliación pura compara snapshots; exportador local escribe un JSON por fuente con reemplazo atómico (`scripts/export_google_sheets.py`). `staging/snapshots/` está ignorado por Git.
- **PENDING:** no hay persistencia Supabase, orquestación de runs, detección operativa de cambios ni importador canónico. La capacidad de detectar cambios está implementada como lógica pura, no como sync conectado.
- **PROPOSED:** persistir versiones crudas y procedencia en staging privado; tras revisión explícita, importar al modelo canónico. Identidad por fila no es estable: número de fila es localizador; hash/multiplicidad requieren resolver ambigüedad conservadoramente.
- **APPLIED:** no confirmado para migraciones de staging.
- **DEPRECATED:** no se identificó protocolo de sync retirado.

La hoja se lee con `FORMATTED_VALUE`; esto conserva valores visibles, no fórmulas ni metadatos de formato. Nunca marcar registros ausentes tras lectura incompleta.
