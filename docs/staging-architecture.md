# Historical source staging architecture

**Status:** approved architecture basis; the additive migration draft received static integrity reviews in Sprints 04.2.1, 04.2.2, and 04.2.3. The migration remains unapplied. No importer or canonical data operation is implemented by this document.

## Existing system

The initial schema migration (`supabase/migrations/20261130003919_initial_schema.sql`) already defines private `sources`, `sync_runs`, `source_records`, and `staged_records` tables. RLS is enabled and there are no public policies for these tables; `anon` and `authenticated` have no grants. This is the right security boundary for staging.

- `sources` currently identifies a worksheet by `(spreadsheet_id, worksheet_name)`, but has no numeric GID.
- `sync_runs` is one run per source, with lifecycle statuses and basic counters.
- `source_records` has a unique `(source_id, external_key)`, current `raw_data`, `row_hash`, row number, last-seen timestamp, and optional canonical debate link. It has no durable snapshot history or missing marker.
- `staged_records` is associated with a run and stores `raw_data`, `normalized_data`, validation messages, and an optional matched debate. Its current statuses (`pending`, `valid`, `rejected`, `matched`, `imported`) do not separate human approval from parser validity or manual corrections.
- The frontend domain and repositories model canonical debates, people, participations, and adjudications only. There is no importer or staging repository in `src/`.

## Source registry

Register exactly one source per worksheet. Use the spreadsheet ID and numeric GID as identity; worksheet titles are descriptive metadata and may change. A migration should add `worksheet_gid BIGINT`, backfill and verify it for active sources, then enforce that active sources have a GID; add uniqueness on `(spreadsheet_id, worksheet_gid)`. Retain the existing title-based unique constraint as a compatibility constraint (Google worksheet titles are unique within a spreadsheet), but do not use it as identity. Keep the most recently observed spreadsheet and worksheet titles for reports.

| Source | Spreadsheet ID | Worksheet GID |
|---|---|---:|
| Entrenamientos 2024-I | `1PYshdWiIQB_YFa4XSU7pPoK7pXjYxXWRajfVFP5xPiw` | 1237167953 |
| Entrenamientos Intensivos 2024-I | `104emZY1KSgGXMYv9sqwT52mPkrGKhwfWGN2v7v9BnKE` | 603860433 |
| Entrenamientos 2024-II | `1q3gH48PbGR3O2e9I9C8U4I2lw_mmrKRDgvq1NgaWJHs` | 1639662621 |
| Proceso de Selección 2024-II | `1JknVlqNxrVusae56-mmKPpbUknZHGo7ZOKakdG_jMWM` | 505102871 |

The sync must fetch metadata, require an exact `sheetId == worksheet_gid` match, and fail that source run with available worksheet names/GIDs if it is absent. It must not choose a tab by position or title fallback. Keep the spreadsheet IDs in a versioned source configuration/registry, never in credentials.

## Proposed data model and migration

Use additive migrations; do not edit the already-applied initial migration.

1. **`sources`** — add `worksheet_gid`, and make `(spreadsheet_id, worksheet_gid)` the stable unique key. Keep names mutable. Seed/update the four known sources idempotently.
2. **`sync_runs`** — retain current per-source run model and lifecycle. Add `rows_new`, `rows_changed`, `rows_missing`, and `rows_unchanged` (or equivalent counters), plus a snapshot checksum and optional structured diagnostics. `rows_read` is the count actually returned. A run may be `completed` only after metadata, header, and all value pages have been read successfully. A partial read is failed and cannot mark unseen rows missing.
3. **`source_records`** — one durable identity per source-row occurrence, not per-run snapshot. Retain a generated UUID/external key, current source row hint, canonical link, last-seen information, and the single authoritative `presence_status` (`present`/`missing`). Add `last_seen_run_id`, `first_missing_run_id`, and `presence_changed_run_id`: the first records the first disappearance only; the latter records the run for the latest actual presence transition. Never delete a record just because it disappeared from a sheet.
4. **`source_record_versions` (new)** — append one immutable observation for each occurrence seen in each successful run: `source_id`, `source_record_id`, `sync_run_id`, row number, raw row values, raw hash, observed time, and the exact header/schema version. A unique `(sync_run_id, source_record_id)` makes retries idempotent; expose a composite unique key including source/run/record/version ID so the staged card can enforce its pointer with a composite FK. Even unchanged observations may have a new version; they do not automatically create another review card.
5. **`staged_records`** — one current reviewable card per durable `source_record`, enforced by a partial unique index on `source_record_id WHERE is_current`; older cards are retained with `is_current=false`. `review_status` (`pending`, `ready`, `needs_review`, `excluded`, `imported`) is the review lifecycle; `import_provenance` is separate metadata and is non-NULL only for imported cards. Its values are `historical_verified` (verified legacy canonical link, with no claim of modern approval) and `modern` (completed new import flow). Each card points to exactly one `source_record_version_id` under review. Retain `sync_run_id` as the run that produced that pointed-to version, with a composite FK ensuring the version belongs to that run and source. When content changes, close the old current card and insert a new current card for the new version in one transaction; never rewrite a closed card. For unchanged content, keep the current card and approval intact while `source_records.last_seen_run_id` advances. Add parser-produced `parsed_data`, separate `manual_overrides`, validation issues, reviewer/review timestamps, approved version/hash, exclusion reason, and `matched_debate_id`. Never conflate parser output with human edits.
6. **`staged_record_events` (new)** — append-only audit events for CLI corrections, approvals, exclusions, presence transitions, content-change re-review, and imports. Keep current presence only in `source_records` and current review only in `staged_records`; events record transitions (`event_type`, actor, time, source version, and relevant before/after payload) as history, not a competing current-state copy. An `AFTER UPDATE OF presence_status` trigger appends missing/reappearance events in the same transaction as the presence change, referencing the run in `presence_changed_run_id`, not the first-missing run.
7. **Optional `debate_recordings`** — add only if the source contains multiple recording URLs that need canonical playback. Multiple `source_records` may link to one `debates` row; a recording relation preserves each distinct recording URL/title without turning a debate into a training-session entity. Existing `debates.video_url` can remain a primary/legacy recording field.

Keep staging tables private with RLS and no `anon`/`authenticated` policies or grants. The initial review workflow is a trusted local CLI, not a frontend. It should connect using a dedicated least-privilege database credential that can read canonical data for matching and write only source registry/staging tables. Keep that credential in an ignored local environment file or secret store; never place it in Vite or the browser. Prefer a restricted Postgres role over a broad service-role key.

## Raw values, parsing, identity, and change detection

Initially preserve the cell values as displayed by Google Sheets, plus the exact original header row, column order, and configured width of 34 columns. Request values with the explicit Sheets API `valueRenderOption=FORMATTED_VALUE` (the API's default, but set it explicitly). This stores formatted/effective values as visible in the sheet, not formulas or cell formatting metadata; formula cells contribute their displayed calculated value. Do not add formula snapshots without a concrete requirement. The Values API may omit trailing empty cells, so pad each stored row to 34 positions with empty values while leaving every returned cell value and its column position unchanged. Store headers/schema with each source version. Parsing creates separate proposed fields; canonical spelling, team/role/result extraction, date conversion, and motion cleanup never replace the raw cells. Keep parser version and warnings so parsed revisions can be reproduced.

Google Sheets exposes row indexes, not a durable row UUID. Therefore row number is a locator, not identity: insertion, sorting, or moving rows changes it. Use this reconciliation strategy:

- Keep a generated durable `source_records.id`/`external_key` after first observation.
- On each complete snapshot, match unchanged rows by a hash of all 34 raw cell values, independent of row number; update the row hint and last-seen run.
- Each `source_records` row represents one durable source-row occurrence. For exact duplicate rows, reconcile the snapshot as a multiset (hash plus occurrence count), preserving a distinct generated identity for every occurrence. Identical copies are inherently indistinguishable; retain their count and identities conservatively, and require review if multiplicity changes or matching is ambiguous. Never collapse duplicate occurrences.
- A changed row has a new hash. Never infer an edit solely from a changed row number. Neighboring unchanged rows may suggest a possible predecessor, but ambiguous edits require review; do not silently transfer a prior identity or correction. If identity cannot be established, stage a new candidate and, after a complete scan, mark the unmatched old occurrence `missing` while preserving its review status.
- After a successful complete scan, set `source_records.presence_status='missing'` for unmatched occurrences and append a missing event. Do not change `staged_records.review_status`: an imported row remains `imported + missing`, an excluded row `excluded + missing`, and a pending row `pending + missing` with an attention event. Never delete source history or linked canonical debate. A failed/incomplete scan does not mark anything missing. Import eligibility requires both `review_status='ready'` and `presence_status='present'`.

This is conservative by design: without a stable ID column in the source (which this project must not add/change), an edited row cannot always be distinguished from deletion plus insertion. Do not silently guess. Hash serialization must be deterministic and include column order, null/empty representation, and a versioned hash algorithm.

## Run lifecycle and change detection algorithm

For each source, independently:

1. Create a `sync_runs` row as `running`, recording start time and the configured GID.
2. Fetch spreadsheet metadata; resolve the exact GID. Validate expected header/34-column shape, while treating header changes as a reviewable schema event.
3. Fetch all values for that worksheet read-only. Preserve source row numbers for diagnostics, but do not use them as the permanent key. Do not infer absence until every page has been fetched.
4. Persist the immutable source snapshot/version and hash; reconcile stable occurrence identities. Compare with the previous complete snapshot to classify new, changed, unchanged, missing, and reappeared. Source-row deletion is a presence transition/event, not a delete operation. For a changed record whose identity is confidently established, use one database transaction in this order: lock the source record; insert the immutable version; close the prior current card by changing only `is_current`; insert exactly one new current card pointing to that version; append events. The partial unique index enforces at most one current card and a deferred constraint trigger enforces exactly one at commit for each source record with cards. Card/version event triggers participate in the transaction, so a failure rolls back the rotation. The new card is `needs_review` when current or historical state was `ready`, `excluded`, or `imported` (preserve those decisions in history); otherwise keep `pending` unless parsing/identity is ambiguous. Do not copy old manual overrides or approval onto the new card. Never touch canonical data. For unchanged content, do not reset review or duplicate the card. For a reappearing exact match, set presence to `present`, append a reappearance event, and preserve its review status unless identity is ambiguous.
5. Parse into separate proposed fields, run validations and duplicate candidate checks, then create/update the one staged card for that source record. Parser errors do not discard raw data.
6. Complete the run with counters and diagnostics. One source failure must not prevent runs for the other sources. If all four are orchestrated together, a small parent batch ID is optional; per-source run results remain authoritative.

Use an advisory lock or equivalent per-source lock to prevent overlapping runs from racing. Make retries idempotent using run/source-record constraints and only publish a snapshot as complete after all persistence succeeds.

## Review states and corrections

Keep two independent state dimensions with one authoritative storage location each:

- `source_records.presence_status`: `present` or `missing`.
- `staged_records.review_status`: the review lifecycle below.

Do not duplicate these current values in another table. `staged_record_events` stores transition events for audit, not current state. Use the requested review model, persisted in lowercase:

- `pending`: newly observed; not yet fully parsed/reviewed.
- `ready`: validation passed and a human explicitly approved the resolved values for import.
- `needs_review`: ambiguity, parser warning/error, duplicate candidate, schema change, changed source after review, or stale correction.
- `excluded`: a human explicitly excluded the row, with a required reason (e.g. a class rather than a debate).
- `imported`: the reviewed item was applied to canonical data by a separate explicit import operation.

### State transitions

| Event | Presence (`source_records`) | Review (`staged_records`) | Event/history and canonical effect |
|---|---|---|---|
| New, unambiguous occurrence | `present` | `pending` (or `needs_review` if parsing/identity is ambiguous) | Create source identity, immutable version, and one current card; record `observed`. No canonical write. |
| Same content in a later complete sync | Remains `present` | Unchanged | Append the version observation and update last-seen metadata; retain card pointer/approval; no duplicate current card. |
| Content modified, identity confidently known | `present` | New current card is `needs_review` if prior card was `ready`, `excluded`, or `imported`; otherwise `pending` unless parsing is ambiguous | Append version; close prior card unchanged except `is_current=false`, then insert a new card for this version/run. Preserve old corrections/approval only in the closed card and event history; do not copy them. No canonical write. |
| Occurrence disappears in a complete sync | `missing` | Unchanged: e.g. `pending` stays `pending`; `excluded` stays `excluded`; `imported` stays `imported` | Append `source_missing`; pending items also get an attention-required detail. Do not delete any staging or canonical row. Incomplete sync makes no presence change. |
| Previously missing occurrence reappears with a safe exact identity/hash match | `present` | Preserve current review status | Append `source_reappeared`; update locator/last-seen. A `ready` item is import-eligible again only after present; imported/excluded remain so. |
| Reappearance/duplicate occurrence cannot be safely matched | New or unresolved occurrence is `present`; old identity remains `missing` until resolved | `needs_review` for the ambiguous current candidate | Append ambiguity event and preserve all occurrence identities; do not merge, transfer approval, or corrections automatically. |
| Imported occurrence changes | `present` | `needs_review` until reviewed again; retain the prior import decision in events | New version only. Canonical rows remain exactly as imported; sync cannot reverse or update them. A later correction/import is a separate explicit workflow. |
| Imported occurrence disappears | `missing` | Remains `imported` | Append missing event. Canonical rows remain unchanged. |
| Excluded occurrence changes | `present` | `needs_review`; prior exclusion reason remains in event history and must be reaffirmed | New version only. Do not silently keep or remove exclusion. No canonical write. |
| Excluded occurrence disappears | `missing` | Remains `excluded` | Append missing event; no canonical write. |

Do not equate parser-valid with human-approved. The migration maps `valid` to `pending`, `matched` and `rejected` to `needs_review`, and never maps any legacy row to `ready`. A legacy `imported` row receives `review_status='imported'` and `import_provenance='historical_verified'` only when its canonical debate exists and equals `source_records.debate_id`, and its source identity and version are resolved. No approval fields are fabricated. An unverifiable legacy import maps to `needs_review` with NULL provenance. If the latest card is pending but an older card for that source record is imported, or `source_records.debate_id` contains a canonical link, make the current card `needs_review`: incomplete legacy reconstructions cannot establish that newer content matches what was imported. Preserve the canonical link and imported card/event; do not transfer imported status, provenance, approval, or corrections to the new version. Contradictory or unassociated legacy evidence stays in `needs_review` for manual resolution.

Parser-owned `parsed_data` is regenerated on source changes; human `manual_overrides` belong to the card/version reviewed and never transfer automatically. A correction made through the local CLI updates only the current card's overrides and appends a `staged_record_events` event; it never edits raw/version rows or a closed card. Approval is an explicit CLI action requiring a reviewer label and approves the exact `source_record_version_id` and raw hash. A composite FK binds `approved_version_id` to the same source, run, and source record; a trigger compares `approved_hash` to the immutable version's actual `raw_hash`. The trigger also locks and reads the source record and rejects approval while it is missing. A card's version pointer cannot be changed in place: source changes rotate to a new card and cannot leave `ready` attached to another version/hash. The CLI writes `reviewed_by`, `reviewed_at`, `approved_version_id`/`approved_hash`, and an approval event. If source content changes, archive the previous card without editing its reviewed fields, insert a new card with empty overrides and no approval, and emit a field-level diff/event. Never automatically reapply corrections to changed source content or overwrite a reviewed value. An unchanged hash leaves approval current. A card may become `ready + missing` after an approved row later disappears because presence and review are independent; that state is ineligible for import.

`import_provenance` is protected by a CHECK and the card trigger. Only the migration backfill can set `historical_verified`; the trigger rejects inserts or updates that try to assign it. Historical imported cards need no modern approval fields and can be archived by changing `is_current=true` to `false`; the existing `updated_at` trigger also advances that system timestamp. No other card field may change during closure. They cannot be edited after closing. A new version after historical import gets a fresh `needs_review` card with NULL provenance, no inherited approval, and no inherited corrections.

A future explicit importer must do one transaction in this order: lock the `source_records` row, then the current `staged_records` card; verify ready/current/present, unambiguous identity, same source/run/record version, approved version equals the card version, and approved hash equals the immutable version hash; create or resolve the canonical debate; update `source_records.debate_id` and `staged_records.matched_debate_id` consistently; transition the card from `ready` to `imported` while setting `import_provenance='modern'`; preserve the exact approval version/hash/reviewer/timestamp; allow the audit trigger to append the `modern_import_completed` event; then commit. The trigger accepts only this ready-to-modern-import transition, checks the version/hash/presence/identity and canonical link, and disallows changing an already reviewed canonical match or approval. Any intermediate failure rolls the entire transaction back, including the event. A direct imported insert or transition without modern approval is rejected. Staging synchronization never performs this canonical operation. The local CLI is not public access or authentication; it is an operator-controlled review boundary.

## Duplicate semantics and domain parsing rules

Keep three concepts distinct:

1. **Repeated source row**: identical/multiset duplicate from the same worksheet; preserve each occurrence and flag it for review rather than silently de-duplicating.
2. **Multiple recordings of one debate**: separate source records that a reviewer may link to the same canonical debate. Preserve each recording separately if multiple URLs are provided.
3. **Independent debate**: a separate canonical `debates` row. “Debate 1” and “Debate 2” normally remain independent; descriptions and participant evidence can inform a human duplicate review but must not auto-merge them. “Parte 1”/“Parte 2” may be separate recordings/parts of one debate; treat as an ambiguity to review, not an automatic split or merge. Do not introduce `TrainingSession`.

Titles that indicate a class should be flagged/excluded only after explicit classification (rule-assisted, reviewable); they must not become debates automatically. Parse a result suffix such as `Ana Gabriela (2ndo lugar)` into a person candidate plus result annotation while preserving the entire original cell/title; the suffix is not evidence that the person is invalid. Keep source people/teams/roles/results/motions as raw strings alongside parsed candidates. Person identity resolution uses canonical person IDs and aliases with human confirmation; name similarity alone never merges people.

## Canonical data protection

Staging sync may write only `sync_runs`, `source_records`, `source_record_versions`, `staged_records`, and append-only `staged_record_events` (and optionally source registry metadata). It must not insert/update/delete `debates`, `persons`, `participations`, `adjudications`, `debate_outcomes`, aliases, or formats. `matched_debate_id` is a candidate/reference only, not authorization to mutate.

Canonical import is a separate future command/action, only for explicitly `ready` rows, with reviewer and approved source hash. Use a transaction, idempotency key, explicit create-vs-link decision, and audit record. No source re-sync may modify imported canonical rows. Any correction to canonical data must use a separate reviewed workflow.

## Risks and decisions for implementation

- **No stable row IDs:** identical duplicates and row edits cannot always be reconciled after reordering; the approved policy is preserve every occurrence and require review for ambiguity. Do not add IDs to the source sheets in this sprint.
- **Multiple recordings:** decide whether a `debate_recordings` canonical table is needed after inspecting the actual URL columns; this is separate from staging and can be deferred.
- **Local database credential provisioning:** an operator must provision a dedicated least-privilege credential for the trusted CLI (prefer a database role restricted to registry/staging writes). Do not use browser credentials. If the deployment cannot provision such a role, explicitly review the operational risk before choosing a broader credential.
- **Migration of any existing staging rows:** inspect counts, duplicate keys, unmapped rows, status meanings, and RLS before mapping. Do not assume staging is empty; stop the migration if ambiguous rows cannot be preserved safely.
- **Source schema drift:** header reorder/addition can invalidate column mapping. Version mappings and stop for review rather than parse against stale positions. Confirm actual headers and mapping before writing the parser.

These are implementation inputs, not blockers to the approved architecture: provision the restricted CLI credential, inspect existing staging row counts/statuses, and capture the actual 34 headers. The recording-table choice is only required if multiple source recordings must become separately browsable canonical media.

## Sprint 04.2 — additive migration plan

This plan is for review before authorization. The migration must not edit the applied initial migration. It must not issue `INSERT`, `UPDATE`, or `DELETE` against canonical debate/person tables. All schema changes and backfills are limited to source/staging tables.

### Pre-migration inspection SQL

Run these read-only queries against the target database and save their outputs with the migration review. They inspect current rows, relationships, status distributions, and access controls; they are not migration statements.

```sql
-- Source registry, current worksheet identity and mappings.
SELECT id, name, spreadsheet_id, worksheet_name, column_mapping, is_active,
       created_at, updated_at
FROM public.sources
ORDER BY name, spreadsheet_id, worksheet_name;

-- Run outcomes and counters, including the most recent run per source.
SELECT s.id AS source_id, s.name, r.status,
       count(r.id) AS run_count,
       max(r.started_at) AS latest_started_at,
       max(r.completed_at) AS latest_completed_at,
       sum(r.rows_read) AS rows_read,
       sum(r.rows_inserted) AS rows_inserted,
       sum(r.rows_updated) AS rows_updated,
       sum(r.rows_skipped) AS rows_skipped,
       sum(r.rows_rejected) AS rows_rejected
FROM public.sources AS s
LEFT JOIN public.sync_runs AS r ON r.source_id = s.id
GROUP BY s.id, s.name, r.status
ORDER BY s.name, r.status;

-- Every source record and potential legacy identity/data gaps.
SELECT source_id, count(*) AS records,
       count(*) FILTER (WHERE external_key IS NULL OR btrim(external_key) = '') AS missing_external_key,
       count(*) FILTER (WHERE source_row_number IS NULL) AS missing_row_hint,
       count(*) FILTER (WHERE row_hash IS NULL) AS missing_hash,
       count(*) FILTER (WHERE debate_id IS NOT NULL) AS linked_to_canonical_debate,
       min(last_seen_at) AS earliest_last_seen,
       max(last_seen_at) AS latest_last_seen
FROM public.source_records
GROUP BY source_id
ORDER BY source_id;

-- Source-record keys must be unique today; retain as a migration precondition.
SELECT source_id, external_key, count(*) AS duplicate_count
FROM public.source_records
GROUP BY source_id, external_key
HAVING count(*) > 1;

-- Review keys that may simply encode a mutable row number; do not auto-trust them.
SELECT id, source_id, external_key, source_row_number, row_hash, last_seen_at
FROM public.source_records
WHERE external_key ~* '^(row|line|index)?[:_-]?[0-9]+$'
   OR external_key = source_row_number::TEXT
ORDER BY source_id, source_row_number NULLS LAST;

-- Legacy staged state counts and completeness before mapping old statuses.
SELECT source_id, status, count(*) AS records,
       count(*) FILTER (WHERE external_key IS NULL OR btrim(external_key) = '') AS missing_external_key,
       count(*) FILTER (WHERE matched_debate_id IS NOT NULL) AS matched_to_canonical_debate,
       min(created_at) AS earliest_created,
       max(created_at) AS latest_created
FROM public.staged_records
GROUP BY source_id, status
ORDER BY source_id, status;

-- Duplicate keys within a single legacy run need explicit occurrence handling.
SELECT sync_run_id, source_id, external_key, count(*) AS duplicate_count
FROM public.staged_records
WHERE external_key IS NOT NULL
GROUP BY sync_run_id, source_id, external_key
HAVING count(*) > 1;

-- Staged rows without their expected run/source or source-record association.
SELECT st.id, st.sync_run_id, st.source_id, st.external_key,
       (r.id IS NOT NULL) AS has_matching_run,
       (sr.id IS NOT NULL) AS has_matching_source_record
FROM public.staged_records AS st
LEFT JOIN public.sync_runs AS r
       ON r.id = st.sync_run_id AND r.source_id = st.source_id
LEFT JOIN public.source_records AS sr
       ON sr.source_id = st.source_id AND sr.external_key = st.external_key
WHERE r.id IS NULL OR (st.external_key IS NOT NULL AND sr.id IS NULL)
ORDER BY st.source_id, st.created_at;

-- Confirm RLS and enumerate any policies on the private source/staging tables.
SELECT c.relname AS table_name, c.relrowsecurity AS rls_enabled,
       c.relforcerowsecurity AS rls_forced
FROM pg_class AS c
JOIN pg_namespace AS n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND c.relname IN ('sources', 'sync_runs', 'source_records', 'staged_records')
ORDER BY c.relname;

SELECT schemaname, tablename, policyname, roles, cmd, qual, with_check
FROM pg_policies
WHERE schemaname = 'public'
  AND tablename IN ('sources', 'sync_runs', 'source_records', 'staged_records')
ORDER BY tablename, policyname;

SELECT table_name,
       has_table_privilege('anon', format('public.%I', table_name), 'SELECT') AS anon_select,
       has_table_privilege('anon', format('public.%I', table_name), 'INSERT') AS anon_insert,
       has_table_privilege('authenticated', format('public.%I', table_name), 'SELECT') AS authenticated_select,
       has_table_privilege('authenticated', format('public.%I', table_name), 'INSERT') AS authenticated_insert
FROM unnest(ARRAY['sources', 'sync_runs', 'source_records', 'staged_records']) AS t(table_name)
ORDER BY table_name;
```

Also inspect actual check/unique/FK constraints and indexes from `pg_constraint`, `pg_indexes`, and `information_schema.columns` before naming or replacing any existing constraint. If the source inventory, current staging rows, or RLS differs from these assumptions, stop and revise the backfill plan first.

### Schema operations

Create one new timestamped SQL migration with these bounded changes:

1. **`sources`**: add nullable `worksheet_gid BIGINT`; map the four configured worksheets by exact spreadsheet ID, then require every active source to have a GID. Add uniqueness on `(spreadsheet_id, worksheet_gid)` after conflict checks; retain the existing `(spreadsheet_id, worksheet_name)` constraint for compatibility. Keep worksheet name descriptive and mutable.
2. **`sync_runs`**: add `worksheet_gid BIGINT` as a run-time snapshot and counters for `rows_new`, `rows_changed`, `rows_missing`, `rows_unchanged`, plus snapshot checksum/completion diagnostics. Keep existing run status and FK. Add/retain composite unique `(id, source_id)` so version/source references can be checked.
3. **`source_records`**: add `presence_status TEXT NOT NULL DEFAULT 'present'` with check `present|missing`; `last_seen_run_id`, `first_missing_run_id`, and `presence_changed_run_id` with composite FKs to `(sync_runs.id, source_id)`; preserve current source data and canonical link. `first_missing_run_id` is set only on the first transition to missing and is never overwritten; `presence_changed_run_id` identifies the run for the latest actual transition, whether disappearance or reappearance. A BEFORE trigger requires this latest run on every status transition and preserves the first missing run; an AFTER trigger writes the event with `sync_run_id=presence_changed_run_id`. Add `UNIQUE (id, source_id)` for child integrity and an index on `(source_id, presence_status)`.
4. **`source_record_versions` (new)**: UUID PK; source, source-record and sync-run FKs; source row hint; `raw_headers JSONB`, exactly 34 `raw_values` JSONB cells; hash and hash algorithm/version; `value_render_option` (complete Sheets snapshots require `FORMATTED_VALUE`); schema/header version; `capture_origin` and `fidelity_status`; observed timestamp. A complete version must be a Google Sheets API capture with both arrays exactly 34 cells; reconstructed/incomplete versions cannot be mislabeled complete. Add FKs `(source_record_id, source_id)` to `source_records` and `(sync_run_id, source_id)` to `sync_runs`; add `UNIQUE (sync_run_id, source_record_id)` and composite uniqueness `(id, source_id, sync_run_id, source_record_id)` for staged pointer integrity. Add indexes by source record and run. Enforce immutability for the local sync role after insert (no update/delete grant or trigger).
5. **`staged_records`**: add nullable `source_record_id`, `source_record_version_id`, `review_status`, `is_current`, and `import_provenance`; parser `parsed_data`, `manual_overrides`, approved version/hash, reviewer/time, exclusion reason, and updated review metadata. `import_provenance` permits only `historical_verified|modern`, is set only for `review_status='imported'`, and is required for imported rows. Add FK `(source_record_id, source_id)` to `source_records` and composite FK `(source_record_version_id, source_id, sync_run_id, source_record_id)` to `source_record_versions`; this ensures the version belongs to the same record and run. Bind approval using composite FK `(approved_version_id, source_id, sync_run_id, source_record_id)` to that same version key; validate exact hash equality in a trigger. Add a partial unique index on `source_record_id WHERE is_current`; add an index on `(review_status, is_current)` and one on `(source_id, review_status, is_current)`. A resolved current card must have a source record/version; an unlinked current card is allowed only in `needs_review` with no version, and cannot be approved/imported. Triggers prevent insertion as non-current or directly as imported, edits to closed cards, stale approvals, pointer changes in place, falsified provenance, and any change other than the one-way `is_current=true -> false` transition when closing a card. A deferred constraint trigger guarantees exactly one current card at commit for each source record with cards. A previously approved card may remain `ready + missing` when presence changes; import still requires `ready + present` under locks. Keep old `status`, row fields and payload columns during this additive migration; do not drop legacy columns until a later reviewed cleanup.
6. **`staged_record_events` (new)**: UUID PK; `source_id`, `source_record_id`, optional `staged_record_id`, `source_record_version_id`, and `sync_run_id`; `event_type`, `actor_label`, `occurred_at`; nullable `review_status_before/after` and `presence_status_before/after`; JSONB `details` for diffs, corrections, and legacy provenance. These before/after values are historical event facts, not another current-state store. Add indexes by source record/time and sync run. Enable RLS, create no `anon`/`authenticated` policies, and grant no public access; operator role may insert events but not update/delete them.
7. **Constraints and privacy**: add named checks for presence/review status, non-empty exclusion reason when `review_status='excluded'`, valid active-card/version relationship, and counter non-negativity. Enable RLS on every new table and keep no public policies/grants. Do not weaken existing staging RLS. Grant only the chosen local operator role the minimum required staging access.

### Legacy status and row backfill

Backfill into the new `review_status`; keep the old `status` column unchanged for audit and rollback. Do not map any state to `ready` during migration:

| Existing `status` | New `review_status` |
|---|---|
| `pending` | `pending` |
| `valid` | `pending` (parser validity is not approval) |
| `matched` | `needs_review`; a candidate match is not approval |
| `rejected` | `needs_review`; do not infer an explicit exclusion from this legacy parser/status label |
| `imported` | `imported` only if the staged row's canonical link can be verified; otherwise `needs_review` |

The migration sets `import_provenance='historical_verified'` only for an imported row whose source record, reconstructed version, matched debate, and existing canonical `source_records.debate_id` all resolve consistently. Historical cards retain NULL approval metadata. The CHECK explicitly requires `import_provenance IS NOT NULL` before testing allowed values: PostgreSQL CHECK accepts TRUE or NULL, so `IN (...)` alone would not reject NULL. The constraint also requires provenance to be NULL in every non-imported state. The trigger permits `modern` only on a `ready -> imported` update with the full approval/presence/identity checks. It rejects every post-backfill attempt to assign `historical_verified`; historical provenance cannot be converted to modern by an UPDATE.

Initialize every existing `source_record.presence_status` to `present`, meaning “last known present”: old schema cannot prove absence from a complete snapshot. Both `first_missing_run_id` and `presence_changed_run_id` remain NULL because legacy schema cannot prove either transition. On a first disappearance, set both to that run; after reappearance, preserve `first_missing_run_id` and advance only `presence_changed_run_id`; on a later disappearance, preserve the original first-missing run and advance the latest-transition run. Each event stores its own run in `staged_record_events.sync_run_id`. Do not infer `missing` from row number or from absence in a later/incomplete legacy run.

For staged rows, link a source identity only by an exact, nonempty, non-row-number-like `(source_id, external_key)` match to an already persisted `source_records` row, and only when that key occurs once within the legacy run. Do not create identities from staging-only keys. Null, duplicate, row-number-like, unmatched, or otherwise ambiguous rows retain their original `staged_records.id` and all legacy payloads, remain unlinked (`source_record_id=NULL`), are set to `needs_review`, and receive an unresolved-identity event with a reason. Keep each such row as an unlinked current review card (`is_current=true`, with no version pointer); readiness/import constraints must make it impossible to approve or import until a human resolves its identity. Create immutable incomplete-reconstruction versions only for safely linked rows. Preserve every old staged row; select the latest safely linked card per identity as `is_current=true`, mark its earlier rows `false`, and retain every unresolved card without grouping it by row number or similarity. Add migration events recording the old status and identity/fidelity decision. Existing source records without a staged row remain intact and become cards on their next complete observation. If any legacy payload cannot be copied without loss or an unambiguous current-card choice cannot be made, stop before applying and produce a human-reviewed exception list.

Presence and review are independent: `source_records.presence_status` alone stores `present|missing`; `staged_records.review_status` alone stores the five review states. Events contain historical transitions, not current-state mirrors. A complete sync can change presence without changing review. A content change may change review without changing presence.

### Migration test and verification plan

1. Run the inspection queries and export pre-migration counts/status summaries. Take a recoverable database backup according to the operator's normal process.
2. Apply the migration once to a disposable copy/branch populated with representative staging fixtures for every legacy status, null/duplicate keys, repeated runs, imported links, and already-present canonical rows. Do not test against production by hand-editing rows or by re-running a partially applied migration.
3. Assert source/staging row counts and raw payload checksums are preserved; all old rows remain represented; only one `is_current=true` row exists per resolved `source_record`; ambiguous records are not approved; imported/excluded/pending statuses and presence are independent; all new FKs/checks/indexes validate.
4. Exercise approval integrity: reject a wrong hash, wrong version, cross-record/source/run version, missing source, ambiguous identity, and direct insertion as `imported`; accept only a current exact-version/hash approval. Confirm that a previously ready row can remain `ready + missing` but cannot pass the import transaction guard, including a concurrent sync marking it missing.
5. Exercise card rotation inside a transaction: close old current card, insert version and new current card, append version/close/create events, and commit; assert exactly one current card. Force failure after each step and assert rollback leaves the original current card and no partial events. Check that pointer edits and edits to closed/imported cards fail.
6. Backfill a source record with imported historical card and later pending observation; assert latest card is `needs_review`, canonical `source_records.debate_id` is preserved, imported history remains, and no approval is fabricated. Also cover verified imported latest row, unverified imported row, excluded plus later changed row, incomplete versions, and ambiguous duplicate occurrences.
7. Assert the migration contains no canonical DML and compare before/after canonical counts and stable checksums for `debates`, `persons`, `person_aliases`, `participations`, `adjudications`, `debate_outcomes`, and format/position tables. These must be identical.
8. Verify `pg_class.relrowsecurity` remains true for all source/staging tables, inspect `pg_policies` for no public policies, and use `has_table_privilege` to confirm `anon`/`authenticated` cannot read or write staging. Verify the restricted CLI role's effective grants separately.
9. Inspect the resulting columns, constraints, FKs, indexes, migration history, and staging counts. Only after review should the separately authorized deployment apply the migration to the target project.
10. Verify a historical verified imported card with NULL `approved_version_id`, `approved_hash`, `reviewed_by`, and `reviewed_at` passes backfill, retains `historical_verified`, closes by changing `is_current` (with only the system `updated_at` timestamp advancing), and rejects any subsequent edit after closing.
11. Verify setting historical provenance by INSERT/UPDATE fails; a modern import succeeds only as `ready -> imported` with `modern` provenance, exact approval version/hash, present source, unique source identity, and a canonical link set consistently in the same transaction. Cover both an already-existing canonical match and setting the source-record/card link during that transaction. Direct imported insert and import without approval fail.
12. Rotate after a historical import: old card remains imported and historical_verified but closes unchanged; new card is needs_review with NULL provenance/approval and empty manual overrides; the source record canonical link remains intact and no canonical row changes.
13. Force failures after canonical link update, card status/provenance update, and automatic event append; each must roll back the entire import transaction, leaving the prior canonical link, card state, and event history unchanged.
14. Exercise presence transitions `present -> missing -> present -> missing`: verify `first_missing_run_id` remains the first disappearance run, `presence_changed_run_id` advances on each transition, and each missing/reappearance event refers to that transition's run. Reject a status transition without a run and reject changing either run reference without a status transition.
15. Verify the provenance CHECK rejects `review_status='imported'` with NULL provenance, rejects unknown provenance values, accepts verified historical imports with NULL modern approval fields, and rejects non-NULL provenance for non-imported states.
16. Apply to a clean isolated schema once; verify a second attempt and representative pre-existing migration-owned columns, tables, indexes, constraints, functions, or triggers abort at the entry guard before backfill. Separately confirm the migration ledger prevents normal re-execution.

No SQL is executed or applied as part of Sprint 04.2.3; this review is static only.

This migration is intentionally one-shot. Its entry guard checks the following named artifacts before any backfill:

- Columns: `sources.worksheet_gid`; `sync_runs.worksheet_gid`, `rows_new`, `rows_changed`, `rows_missing`, `rows_unchanged`, `snapshot_checksum`, `completion_details`; `source_records.presence_status`, `last_seen_run_id`, `first_missing_run_id`, `presence_changed_run_id`; and every new `staged_records` column (`source_record_id`, `source_record_version_id`, `review_status`, `is_current`, `parsed_data`, `manual_overrides`, `approved_version_id`, `approved_hash`, `reviewed_by`, `reviewed_at`, `exclusion_reason`, `import_provenance`).
- Tables: `source_record_versions`, `staged_record_events`.
- Named indexes, constraints, helper functions, and non-internal triggers created by this migration. The exact names are listed in the one-shot guard in the SQL; constraints intrinsic to the two new tables are covered by the table-existence checks.

The guard rejects a detected prior application or partial/manual attempt. It cannot detect semantically equivalent artifacts created under different names, a migration-history row after every artifact has been manually removed, incompatible definitions hidden behind renames, or a partial change limited to RLS/grants/policies. Ordinary schema preflight and isolated testing remain necessary. `IF NOT EXISTS` clauses are only DDL safeguards; they do not make the legacy data backfill repeatable. Apply through the migration ledger exactly once, and resolve any guard failure by inspecting migration history and schema rather than rerunning or trying to repair in place.

When implementation and testing are complete and a later explicit production authorization is given, preview the linked target with `supabase db push --dry-run --remote`, then apply pending migrations with `supabase db push --remote`. The latter is the applying command; it is intentionally not run in this sprint. Check the resolved target before confirming. See the [Supabase CLI `db push` reference](https://supabase.com/docs/reference/cli/supabase-db-push).

## Implementation sequence after Sprint 04.2 approval

1. Resolve preflight inventory exceptions; confirm four source GIDs and 34 headers; provision the restricted local CLI database credential.
2. Finalize and test the additive migration/backfill against a disposable database; review canonical data invariance and private RLS before deployment.
3. Implement typed source configuration and Google Sheets reads with explicit `FORMATTED_VALUE`, metadata/GID verification, and complete-snapshot semantics.
4. Implement deterministic 34-column hashing and conservative occurrence reconciliation; test insert, move, edit, delete, duplicate and reappearance cases.
5. Implement immutable versions and current staged card upserts, with separate presence/review transitions and append-only events. Test partial failures never mark rows missing.
6. Implement parser fields and local CLI correction/approval/exclusion commands with version-bound approvals and protected overrides.
7. Verify staging-only database permissions and canonical non-mutation; run dry-run and controlled staging syncs. No frontend UI or canonical import is part of this sequence.

## Files to change in the implementation sprint

Expected changes, subject to final choices above:

- **New** `supabase/migrations/<timestamp>_staging_versions_and_source_gids.sql` — additive source GID, version history, one-card cardinality, review state/correction/audit constraints and indexes; optional recordings only if required.
- **New** `scripts/sync_google_sheets.py` plus small parser/reconciliation modules under `scripts/` — source reads, snapshots, diffs, staging writes, and strict no-canonical-write separation.
- **New** local CLI review module/entrypoint under `scripts/` — inspect, correct, approve, and exclude staged records with audit events.
- **Modify** `pyproject.toml` and `uv.lock` — Google Sheets/Supabase client dependencies if needed by the chosen trusted runtime.
- **Modify** `README.md` — setup, credentials, read-only source scopes, dry-run/sync behavior and operator workflow.
- **Modify** `scripts/test_google_sheets.py` only if it is shared for metadata/value fetching; keep the connectivity test independently runnable.
- **Potentially modify** `supabase/config.jsonc` only if a trusted server-side function is selected; no frontend changes are required for a CLI-only staging sprint.
- **New tests** under `tests/` for identity reconciliation, row movement/insertion/deletion, duplicate rows, parser edge cases, review corrections, partial failures, and canonical-write boundary.

The initial migration, canonical rows, frontend, and original spreadsheets should remain unchanged.
