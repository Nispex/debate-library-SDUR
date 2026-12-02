# Deploy frontend a Cloudflare Pages

## Estado

- **IMPLEMENTED:** aplicación estática React/Vite; build `npm run build`, salida `dist/`.
- **PENDING:** crear proyecto Pages y cargar variables de entorno de producción.
- No se requiere Worker, Pages Function ni variable privada para el frontend.

## Configuración del proyecto Pages

Conecta el repositorio Git y usa:

| Ajuste | Valor |
|---|---|
| Root directory | `/` |
| Framework preset | React (Vite) |
| Build command | `npm run build` |
| Build output directory | `dist` |
| Production branch | La rama que se use para publicar |

Cloudflare documenta `npm run build` y `dist` para React (Vite). La app usa rutas cliente; Pages aplica fallback SPA si no se añade un `404.html` en la raíz del output. No crear un `404.html` raíz sin cambiar antes la estrategia de rutas.

## Variables de build

En Pages → Settings → Variables and Secrets, configura en Production y Preview según corresponda:

- `VITE_DATA_SOURCE=supabase`
- `VITE_SUPABASE_URL=https://<project-ref>.supabase.co`
- `VITE_SUPABASE_ANON_KEY=<clave pública anon/publishable>`

Vite incorpora variables `VITE_*` al bundle público. Solo debe usarse la clave pública Supabase con políticas SELECT adecuadas. **Nunca** definir `SUPABASE_SERVICE_ROLE_KEY`, una secret key ni credenciales de Google en estas variables. Los cambios de variables requieren un nuevo deploy.

## Antes de publicar

1. Verificar que la rama/revisión que se conectará contiene los cambios deseados y que no incluye `.env.local`, `credentials/`, snapshots o reportes locales.
2. Ejecutar `npm ci` y `npm run build` localmente.
3. Confirmar en Cloudflare el proyecto, rama de producción y valores de las tres variables.
4. Desplegar y probar `/`, `/explore`, `/speakers` y una ruta de detalle recargada directamente.
5. En Explore, probar “All debates” además del filtro predeterminado “With video”.

El `.gitignore` excluye configuraciones `.env.*` (excepto `.env.example`), credenciales, `dist`, dependencias, snapshots y `staging/reports/` que pueden contener valores originales. Los reportes locales no son necesarios para construir el frontend.
