# Fuentes de datos

Cuatro configuraciones versionadas están en `staging/sources/`; cada fuente usa hoja `Debates`, GID numérico, 34 cabeceras y `FORMATTED_VALUE`. Una ejecución de solo lectura anterior comprobó acceso y cuentas 40, 24, 48 y 24 filas respectivamente; los snapshots locales están en `staging/snapshots/`, ignorados por Git.

| ID | Hoja/GID | Archivo |
|---|---|---|
| `entrenamientos-2024-i` | Debates / 1237167953 | `entrenamientos-2024-i.v1.json` |
| `entrenamientos-intensivos-2024-i` | Debates / 603860433 | `entrenamientos-intensivos-2024-i.v1.json` |
| `entrenamientos-2024-ii` | Debates / 1639662621 | `entrenamientos-2024-ii.v1.json` |
| `proceso-de-seleccion-2024-ii` | Debates / 505102871 | `proceso-de-seleccion-2024-ii.v1.json` |

Cabeceras compartidas: `title`, `fecha`, `diapositiva`, `mocion`, `idioma`; cuatro equipos; ocho posiciones BP con columnas `_spks`; `primero`–`cuarto`; `chair`, `panelistas`, `url`, `estado_extraccion`, `error_extraccion`. Los nombres sugieren significados, pero no certifican que cada fila sea debate ni que cada campo esté normalizado.

- **IMPLEMENTED:** configs y lector/exportador local.
- **PENDING:** clasificación/importación fila por fila y validación semántica continua.
- **PROPOSED:** conservar las 34 cadenas y cabeceras junto con fuente, GID, número de fila y hashes.
- **APPLIED:** registro remoto y estado de snapshots no verificados aquí.
- **DEPRECATED:** ninguna fuente retirada identificada.
