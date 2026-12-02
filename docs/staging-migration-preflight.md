# Staging migration preflight inventory

**Date:** 2026-11-30

**Purpose:** Sprint 04.2 staging schema preparation.
**Important:** this is a local repository inventory plus a record of an attempted read-only remote probe. It is **not** a successful inventory of the configured Supabase project's live schema or data. Do not treat the migration as cleared for deployment.

## Access and safety result

- `.env.local` contains only the public frontend configuration names `VITE_SUPABASE_URL` and `VITE_SUPABASE_ANON_KEY`. Their values were not printed or copied into this report.
- No `SUPABASE_DB_URL`, `DATABASE_URL`, Postgres credential, or service-role key was found in the process environment. No elevated secret was read or used.
- The configured frontend key is an anon/publishable key. The local applied migration explicitly revokes its staging table access, so it cannot inspect staging rows, policies, constraints or effective staging privileges.
- Read-only HTTP GET probes using the configured public key were attempted for `sources`, `sync_runs`, `source_records`, and `staged_records` with `limit=0`/count metadata. All four failed with `URLError` before receiving an HTTP response because DNS/network access to the Supabase endpoint was unavailable. No data was returned or modified.
- `psql` and the Supabase CLI are not installed. Docker is installed, but `docker info` failed with permission denied on `/var/run/docker.sock`; there is no usable isolated database engine in this workspace.
- `supabase/.temp` contains linked-project CLI metadata, but no CLI executable is available. The pooler URL and any credential-bearing metadata were not opened. `supabase/config.jsonc` is the repository's Supabase config; there is no `supabase/config.toml`.

**Conclusion:** live schema, rows, actual constraints, source identities, remote RLS policies and effective role grants remain unknown. No production SQL was executed. Do not apply the prepared migration until a successful read-only inventory and isolated migration test are available.

## Repository schema inspected

The only migration file present is `supabase/migrations/20261130003919_initial_schema.sql`; no later migration exists in the repository.

| Table | Local migration definition / constraints |
|---|---|
| `sources` | `id`, `name`, `spreadsheet_id`, `worksheet_name`, `column_mapping`, `is_active`, timestamps; unique `(spreadsheet_id, worksheet_name)`. No GID column. |
| `sync_runs` | FK `source_id`; status check `pending/running/completed/completed_with_errors/failed`; counters `rows_read/inserted/updated/skipped/rejected`; nonnegative counter check; unique `(id, source_id)`. |
| `source_records` | FK `source_id`, nullable canonical `debate_id`, nonnull `external_key`, nullable row number/hash, current `raw_data`, last-seen/timestamps; unique `(source_id, external_key)` and positive row-number check. No presence state or immutable versions. |
| `staged_records` | FK `(sync_run_id, source_id)` to `sync_runs`; nullable row number/external key; `raw_data`, `normalized_data`, validation JSON; status check `pending/valid/rejected/matched/imported`; nullable canonical `matched_debate_id`; positive row-number check. No source-record/version identity or current-card marker. |

The initial migration enables RLS for all four staging tables, creates no public policies for them, and revokes all access from `anon` and `authenticated`. It does not define a restricted operator role. This is a statement about the checked-in migration only; remote policy/grant state was not verified.

The repository config declares Supabase DB port 54322 and Postgres major version 17 for local development, but that config is not a live connection. Package dependencies include the frontend `@supabase/supabase-js` client and Google API Python packages; no Postgres Python driver is declared. The config file sets no remote database credential.

## Remote inventory status

The read-only SQL inspection queries in `docs/staging-architecture.md` were not executable in this environment because no SQL connection client/credential is available. No row counts, status counts, null/duplicate key counts, imported links, actual remote columns, constraints, indexes, foreign keys, RLS policies or effective grants can be reported yet.

Required before migration authorization:

1. Provide a network path and a dedicated database credential with **read-only** access to the catalog and the four staging tables (or run the inspection queries and provide their output). Do not use the browser anon key for private staging, and do not use `service_role` as an inspection shortcut.
2. Execute and save the preflight SELECT queries in `docs/staging-architecture.md`, plus catalog inspection for columns/types, constraints, indexes, FKs, RLS flags/policies and role privileges.
3. Resolve any active source without a verified spreadsheet/GID mapping; inspect `external_key` generation before trusting existing keys; preserve null, duplicate, row-number-like and otherwise ambiguous keys as unlinked history.
4. Provision an isolated disposable PostgreSQL/Supabase database or project with the same schema version and representative staging fixtures. Docker socket access or another authorized isolated DB is required to run the migration tests.
5. Decide and provision a restricted local CLI role that can read canonical data only as needed for matching and write staging tables only. Confirm its effective grants before implementing sync/review operations.

The guarded draft is [20261130120000_staging_versions_and_source_gids.sql](../supabase/migrations/20261130120000_staging_versions_and_source_gids.sql). It is based on the checked-in migration and has **not** been executed or tested. Its compatibility with remote state and data backfill behavior are unverified; it must not be pushed until the missing preflight and isolated test are completed.
