-- Sprint 04.2 additive staging migration.
-- PREPARED ONLY: do not apply until live preflight and isolated tests pass.
-- This migration intentionally contains no DML against canonical debate/person tables.

BEGIN;

-- This is a one-shot migration, not a repeatable backfill. Abort before any
-- writes if a migration-owned artifact is already present (applied or partial).
DO $one_shot_guard$
BEGIN
    IF EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND (
            (table_name = 'sources' AND column_name = 'worksheet_gid')
            OR (table_name = 'sync_runs' AND column_name IN (
                'worksheet_gid', 'rows_new', 'rows_changed', 'rows_missing',
                'rows_unchanged', 'snapshot_checksum', 'completion_details'
            ))
            OR (table_name = 'source_records' AND column_name IN (
                'presence_status', 'last_seen_run_id', 'first_missing_run_id',
                'presence_changed_run_id'
            ))
            OR (table_name = 'staged_records' AND column_name IN (
                'source_record_id', 'source_record_version_id', 'review_status',
                'is_current', 'parsed_data', 'manual_overrides', 'approved_version_id',
                'approved_hash', 'reviewed_by', 'reviewed_at', 'exclusion_reason',
                'import_provenance'
            ))
        )
    ) OR to_regclass('public.source_record_versions') IS NOT NULL
      OR to_regclass('public.staged_record_events') IS NOT NULL
      OR EXISTS (
          SELECT 1 FROM pg_class c
          JOIN pg_namespace n ON n.oid = c.relnamespace
          WHERE n.nspname = 'public'
            AND c.relname IN (
                'sources_spreadsheet_gid_unique', 'sync_runs_id_source_unique_idx',
                'source_records_id_source_unique', 'source_records_presence_idx',
                'source_record_versions_record_idx', 'source_record_versions_run_idx',
                'staged_record_events_record_time_idx', 'staged_record_events_run_idx',
                'staged_records_one_current_per_source_record',
                'staged_records_current_review_idx', 'staged_records_source_current_review_idx'
            )
      )
      OR EXISTS (
          SELECT 1 FROM pg_constraint con
          JOIN pg_class c ON c.oid = con.conrelid
          JOIN pg_namespace n ON n.oid = c.relnamespace
          WHERE n.nspname = 'public'
            AND con.conname IN (
              'sources_active_worksheet_gid_check', 'sync_runs_new_counters_check',
              'source_records_presence_status_check', 'source_records_last_seen_run_fk',
              'source_records_first_missing_run_fk', 'source_records_presence_changed_run_fk',
              'staged_records_record_source_fk',
              'staged_records_version_pointer_fk', 'staged_records_approved_version_fk',
              'staged_records_review_status_check', 'staged_records_current_identity_check',
              'staged_records_ready_approval_check', 'staged_records_imported_identity_check',
              'staged_records_import_provenance_check', 'staged_records_exclusion_reason_check',
              'staged_record_events_run_source_fk'
          )
      )
      OR EXISTS (
          SELECT 1 FROM pg_proc p
          JOIN pg_namespace n ON n.oid = p.pronamespace
          WHERE n.nspname = 'public'
            AND p.proname IN (
                'reject_immutable_staging_history_mutation', 'protect_source_record_identity',
                'protect_source_presence_transition', 'protect_staged_record_card',
                'assert_source_record_has_current_card', 'enforce_source_record_current_card',
                'record_staged_card_event', 'record_source_version_event',
                'record_source_presence_event'
            )
      )
      OR EXISTS (
          SELECT 1 FROM pg_trigger t
          JOIN pg_class c ON c.oid = t.tgrelid
          JOIN pg_namespace n ON n.oid = c.relnamespace
          WHERE n.nspname = 'public' AND NOT t.tgisinternal
            AND t.tgname IN (
                'source_record_versions_immutable', 'staged_record_events_immutable',
                'staged_records_closed_card_immutable', 'source_records_identity_immutable',
                'source_records_presence_transition_guard', 'staged_records_current_card_deferred',
                'staged_records_audit_event', 'source_record_versions_audit_event',
                'source_records_presence_audit_event'
            )
      ) THEN
        RAISE EXCEPTION 'Staging migration 20261130120000 is already or partially present; inspect migration history and schema, then resolve manually instead of rerunning its backfill';
    END IF;
END;
$one_shot_guard$;

-- Fail closed if the remote schema differs from the checked-in initial migration.
DO $preflight$
BEGIN
    IF to_regclass('public.sources') IS NULL
       OR to_regclass('public.sync_runs') IS NULL
       OR to_regclass('public.source_records') IS NULL
       OR to_regclass('public.staged_records') IS NULL THEN
        RAISE EXCEPTION 'Staging migration preflight failed: one or more expected staging tables are missing';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'sources'
          AND column_name = 'spreadsheet_id'
    ) OR NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'sources'
          AND column_name = 'worksheet_name'
    ) OR NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'sync_runs'
          AND column_name = 'rows_read'
    ) OR NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'source_records'
          AND column_name = 'external_key'
    ) OR NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'staged_records'
          AND column_name = 'status'
    ) THEN
        RAISE EXCEPTION 'Staging migration preflight failed: required legacy columns do not match the reviewed schema';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'public'
          AND c.relname IN ('sources', 'sync_runs', 'source_records', 'staged_records')
          AND NOT c.relrowsecurity
    ) THEN
        RAISE EXCEPTION 'Staging migration preflight failed: RLS is not enabled on every existing staging table';
    END IF;
END;
$preflight$;

-- Source worksheet identity. Keep the old title constraint and columns for compatibility.
ALTER TABLE public.sources
    ADD COLUMN IF NOT EXISTS worksheet_gid BIGINT;

DO $source_conflicts$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM public.sources s
        JOIN (VALUES
            ('1PYshdWiIQB_YFa4XSU7pPoK7pXjYxXWRajfVFP5xPiw'::TEXT, 1237167953::BIGINT),
            ('104emZY1KSgGXMYv9sqwT52mPkrGKhwfWGN2v7v9BnKE'::TEXT, 603860433::BIGINT),
            ('1q3gH48PbGR3O2e9I9C8U4I2lw_mmrKRDgvq1NgaWJHs'::TEXT, 1639662621::BIGINT),
            ('1JknVlqNxrVusae56-mmKPpbUknZHGo7ZOKakdG_jMWM'::TEXT, 505102871::BIGINT)
        ) AS configured(spreadsheet_id, worksheet_gid)
          ON configured.spreadsheet_id = s.spreadsheet_id
        WHERE s.worksheet_gid IS NOT NULL
          AND s.worksheet_gid <> configured.worksheet_gid
    ) THEN
        RAISE EXCEPTION 'Staging migration preflight failed: a configured spreadsheet already has a different worksheet_gid';
    END IF;
END;
$source_conflicts$;

DO $source_registry_preflight$
BEGIN
    IF EXISTS (
        SELECT configured.spreadsheet_id
        FROM (VALUES
            ('1PYshdWiIQB_YFa4XSU7pPoK7pXjYxXWRajfVFP5xPiw'::TEXT, 1237167953::BIGINT),
            ('104emZY1KSgGXMYv9sqwT52mPkrGKhwfWGN2v7v9BnKE'::TEXT, 603860433::BIGINT),
            ('1q3gH48PbGR3O2e9I9C8U4I2lw_mmrKRDgvq1NgaWJHs'::TEXT, 1639662621::BIGINT),
            ('1JknVlqNxrVusae56-mmKPpbUknZHGo7ZOKakdG_jMWM'::TEXT, 505102871::BIGINT)
        ) AS configured(spreadsheet_id, worksheet_gid)
        LEFT JOIN public.sources s ON s.spreadsheet_id = configured.spreadsheet_id
        WHERE s.id IS NULL
    ) THEN
        RAISE EXCEPTION 'Staging migration preflight failed: one or more of the four verified sources is not registered; populate source metadata after read-only verification before retrying';
    END IF;
END;
$source_registry_preflight$;

UPDATE public.sources s
SET worksheet_gid = configured.worksheet_gid
FROM (VALUES
    ('1PYshdWiIQB_YFa4XSU7pPoK7pXjYxXWRajfVFP5xPiw'::TEXT, 1237167953::BIGINT),
    ('104emZY1KSgGXMYv9sqwT52mPkrGKhwfWGN2v7v9BnKE'::TEXT, 603860433::BIGINT),
    ('1q3gH48PbGR3O2e9I9C8U4I2lw_mmrKRDgvq1NgaWJHs'::TEXT, 1639662621::BIGINT),
    ('1JknVlqNxrVusae56-mmKPpbUknZHGo7ZOKakdG_jMWM'::TEXT, 505102871::BIGINT)
) AS configured(spreadsheet_id, worksheet_gid)
WHERE s.spreadsheet_id = configured.spreadsheet_id
  AND s.worksheet_gid IS NULL;

-- Do not silently leave active sources without numeric worksheet identity.
DO $active_sources$
BEGIN
    IF EXISTS (SELECT 1 FROM public.sources WHERE is_active AND worksheet_gid IS NULL) THEN
        RAISE EXCEPTION 'Staging migration preflight failed: active sources remain unmapped; inspect sources and resolve their GIDs before retrying';
    END IF;
END;
$active_sources$;

CREATE UNIQUE INDEX IF NOT EXISTS sources_spreadsheet_gid_unique
    ON public.sources (spreadsheet_id, worksheet_gid)
    WHERE worksheet_gid IS NOT NULL;

DO $source_check$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.sources'::regclass
          AND conname = 'sources_active_worksheet_gid_check'
    ) THEN
        ALTER TABLE public.sources
            ADD CONSTRAINT sources_active_worksheet_gid_check
            CHECK (NOT is_active OR worksheet_gid IS NOT NULL) NOT VALID;
    END IF;
END;
$source_check$;
ALTER TABLE public.sources VALIDATE CONSTRAINT sources_active_worksheet_gid_check;

-- Record the exact source configuration used by each future run.
ALTER TABLE public.sync_runs
    ADD COLUMN IF NOT EXISTS worksheet_gid BIGINT,
    ADD COLUMN IF NOT EXISTS rows_new INTEGER NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS rows_changed INTEGER NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS rows_missing INTEGER NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS rows_unchanged INTEGER NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS snapshot_checksum TEXT,
    ADD COLUMN IF NOT EXISTS completion_details JSONB NOT NULL DEFAULT '{}'::jsonb;

UPDATE public.sync_runs r
SET worksheet_gid = s.worksheet_gid
FROM public.sources s
WHERE r.source_id = s.id
  AND r.worksheet_gid IS NULL;

DO $sync_unique$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.sync_runs'::regclass
          AND conname = 'sync_runs_id_source_unique'
    ) THEN
        CREATE UNIQUE INDEX IF NOT EXISTS sync_runs_id_source_unique_idx
            ON public.sync_runs (id, source_id);
    END IF;
END;
$sync_unique$;

DO $sync_counter_check$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.sync_runs'::regclass
          AND conname = 'sync_runs_new_counters_check'
    ) THEN
        ALTER TABLE public.sync_runs
            ADD CONSTRAINT sync_runs_new_counters_check
            CHECK (rows_new >= 0 AND rows_changed >= 0 AND rows_missing >= 0 AND rows_unchanged >= 0)
            NOT VALID;
    END IF;
END;
$sync_counter_check$;
ALTER TABLE public.sync_runs VALIDATE CONSTRAINT sync_runs_new_counters_check;

-- Presence belongs to the source occurrence, not to review status.
ALTER TABLE public.source_records
    ADD COLUMN IF NOT EXISTS presence_status TEXT NOT NULL DEFAULT 'present',
    ADD COLUMN IF NOT EXISTS last_seen_run_id UUID,
    ADD COLUMN IF NOT EXISTS first_missing_run_id UUID,
    ADD COLUMN IF NOT EXISTS presence_changed_run_id UUID;

CREATE UNIQUE INDEX IF NOT EXISTS source_records_id_source_unique
    ON public.source_records (id, source_id);
CREATE INDEX IF NOT EXISTS source_records_presence_idx
    ON public.source_records (source_id, presence_status);

DO $legacy_key_preflight$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM public.source_records
        WHERE external_key IS NOT NULL AND btrim(external_key) <> ''
        GROUP BY source_id, external_key
        HAVING count(*) > 1
    ) THEN
        RAISE EXCEPTION 'Staging migration preflight failed: duplicate persisted source external_keys must be reviewed before identity backfill';
    END IF;
END;
$legacy_key_preflight$;

DO $source_record_constraints$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.source_records'::regclass
          AND conname = 'source_records_presence_status_check'
    ) THEN
        ALTER TABLE public.source_records
            ADD CONSTRAINT source_records_presence_status_check
            CHECK (presence_status IN ('present', 'missing')) NOT VALID;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.source_records'::regclass
          AND conname = 'source_records_last_seen_run_fk'
    ) THEN
        ALTER TABLE public.source_records
            ADD CONSTRAINT source_records_last_seen_run_fk
            FOREIGN KEY (last_seen_run_id, source_id)
            REFERENCES public.sync_runs (id, source_id) ON DELETE RESTRICT NOT VALID;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.source_records'::regclass
          AND conname = 'source_records_first_missing_run_fk'
    ) THEN
        ALTER TABLE public.source_records
            ADD CONSTRAINT source_records_first_missing_run_fk
            FOREIGN KEY (first_missing_run_id, source_id)
            REFERENCES public.sync_runs (id, source_id) ON DELETE RESTRICT NOT VALID;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.source_records'::regclass
          AND conname = 'source_records_presence_changed_run_fk'
    ) THEN
        ALTER TABLE public.source_records
            ADD CONSTRAINT source_records_presence_changed_run_fk
            FOREIGN KEY (presence_changed_run_id, source_id)
            REFERENCES public.sync_runs (id, source_id) ON DELETE RESTRICT NOT VALID;
    END IF;
END;
$source_record_constraints$;
ALTER TABLE public.source_records VALIDATE CONSTRAINT source_records_presence_status_check;
ALTER TABLE public.source_records VALIDATE CONSTRAINT source_records_last_seen_run_fk;
ALTER TABLE public.source_records VALIDATE CONSTRAINT source_records_first_missing_run_fk;
ALTER TABLE public.source_records VALIDATE CONSTRAINT source_records_presence_changed_run_fk;

-- Immutable row observations. Legacy staging payloads are explicitly not called source snapshots.
CREATE TABLE IF NOT EXISTS public.source_record_versions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    source_id UUID NOT NULL REFERENCES public.sources(id) ON DELETE RESTRICT,
    source_record_id UUID NOT NULL,
    sync_run_id UUID NOT NULL,
    source_row_number INTEGER,
    raw_headers JSONB,
    raw_values JSONB NOT NULL,
    raw_hash TEXT NOT NULL,
    hash_algorithm TEXT NOT NULL,
    value_render_option TEXT,
    schema_version TEXT,
    capture_origin TEXT NOT NULL,
    fidelity_status TEXT NOT NULL,
    observed_at TIMESTAMPTZ NOT NULL,
    metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT source_record_versions_record_source_fk
        FOREIGN KEY (source_record_id, source_id)
        REFERENCES public.source_records (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT source_record_versions_run_source_fk
        FOREIGN KEY (sync_run_id, source_id)
        REFERENCES public.sync_runs (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT source_record_versions_row_number_check
        CHECK (source_row_number IS NULL OR source_row_number > 0),
    CONSTRAINT source_record_versions_origin_check
        CHECK (capture_origin IN ('google_sheets_api', 'legacy_staging_reconstruction')),
    CONSTRAINT source_record_versions_fidelity_check
        CHECK (fidelity_status IN ('complete', 'reconstructed', 'incomplete')),
    CONSTRAINT source_record_versions_complete_origin_check
        CHECK (fidelity_status <> 'complete' OR capture_origin = 'google_sheets_api'),
    CONSTRAINT source_record_versions_render_option_check
        CHECK (value_render_option IS NULL OR value_render_option = 'FORMATTED_VALUE'),
    CONSTRAINT source_record_versions_complete_payload_check
        CHECK (
            CASE
                WHEN fidelity_status <> 'complete' THEN TRUE
                WHEN value_render_option IS DISTINCT FROM 'FORMATTED_VALUE' THEN FALSE
                WHEN jsonb_typeof(raw_headers) IS DISTINCT FROM 'array' THEN FALSE
                WHEN jsonb_array_length(raw_headers) <> 34 THEN FALSE
                WHEN jsonb_typeof(raw_values) IS DISTINCT FROM 'array' THEN FALSE
                WHEN jsonb_array_length(raw_values) <> 34 THEN FALSE
                ELSE TRUE
            END
        ),
    CONSTRAINT source_record_versions_run_record_unique
        UNIQUE (sync_run_id, source_record_id),
    CONSTRAINT source_record_versions_composite_unique
        UNIQUE (id, source_id, sync_run_id, source_record_id)
);

CREATE INDEX IF NOT EXISTS source_record_versions_record_idx
    ON public.source_record_versions (source_record_id, observed_at DESC);
CREATE INDEX IF NOT EXISTS source_record_versions_run_idx
    ON public.source_record_versions (sync_run_id, source_id);

-- New current review state and version pointers. Keep all original staging columns/statuses.
ALTER TABLE public.staged_records
    ADD COLUMN IF NOT EXISTS source_record_id UUID,
    ADD COLUMN IF NOT EXISTS source_record_version_id UUID,
    ADD COLUMN IF NOT EXISTS review_status TEXT NOT NULL DEFAULT 'pending',
    ADD COLUMN IF NOT EXISTS is_current BOOLEAN NOT NULL DEFAULT FALSE,
    ADD COLUMN IF NOT EXISTS parsed_data JSONB,
    ADD COLUMN IF NOT EXISTS manual_overrides JSONB NOT NULL DEFAULT '{}'::jsonb,
    ADD COLUMN IF NOT EXISTS approved_version_id UUID,
    ADD COLUMN IF NOT EXISTS approved_hash TEXT,
    ADD COLUMN IF NOT EXISTS reviewed_by TEXT,
    ADD COLUMN IF NOT EXISTS reviewed_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS exclusion_reason TEXT,
    ADD COLUMN IF NOT EXISTS import_provenance TEXT;

CREATE TABLE IF NOT EXISTS public.staged_record_events (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    source_id UUID NOT NULL REFERENCES public.sources(id) ON DELETE RESTRICT,
    source_record_id UUID,
    staged_record_id UUID REFERENCES public.staged_records(id) ON DELETE RESTRICT,
    source_record_version_id UUID,
    sync_run_id UUID,
    event_type TEXT NOT NULL,
    actor_label TEXT NOT NULL,
    occurred_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    review_status_before TEXT,
    review_status_after TEXT,
    presence_status_before TEXT,
    presence_status_after TEXT,
    details JSONB NOT NULL DEFAULT '{}'::jsonb,
    CONSTRAINT staged_record_events_record_source_fk
        FOREIGN KEY (source_record_id, source_id)
        REFERENCES public.source_records (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT staged_record_events_version_fk
        FOREIGN KEY (source_record_version_id, source_id, sync_run_id, source_record_id)
        REFERENCES public.source_record_versions (id, source_id, sync_run_id, source_record_id)
        ON DELETE RESTRICT,
    CONSTRAINT staged_record_events_review_before_check
        CHECK (review_status_before IS NULL OR review_status_before IN ('pending', 'ready', 'needs_review', 'excluded', 'imported')),
    CONSTRAINT staged_record_events_review_after_check
        CHECK (review_status_after IS NULL OR review_status_after IN ('pending', 'ready', 'needs_review', 'excluded', 'imported')),
    CONSTRAINT staged_record_events_presence_before_check
        CHECK (presence_status_before IS NULL OR presence_status_before IN ('present', 'missing')),
    CONSTRAINT staged_record_events_presence_after_check
        CHECK (presence_status_after IS NULL OR presence_status_after IN ('present', 'missing'))
);

CREATE INDEX IF NOT EXISTS staged_record_events_record_time_idx
    ON public.staged_record_events (source_record_id, occurred_at DESC);
CREATE INDEX IF NOT EXISTS staged_record_events_run_idx
    ON public.staged_record_events (sync_run_id);

-- Link legacy rows only when an existing persisted external key is unambiguous.
-- Never derive identity from row number, content similarity, or a new guess.
WITH ambiguous_run_keys AS (
    SELECT sync_run_id, source_id, external_key
    FROM public.staged_records
    WHERE external_key IS NOT NULL AND btrim(external_key) <> ''
    GROUP BY sync_run_id, source_id, external_key
    HAVING count(*) > 1
)
UPDATE public.staged_records st
SET source_record_id = sr.id
FROM public.source_records sr
WHERE st.source_id = sr.source_id
  AND st.external_key = sr.external_key
  AND st.source_record_id IS NULL
  AND st.external_key IS NOT NULL
  AND btrim(st.external_key) <> ''
  AND st.external_key !~* '^(row|line|index)?[:_-]?[0-9]+$'
  AND (st.source_row_number IS NULL OR st.external_key <> st.source_row_number::TEXT)
  AND NOT EXISTS (
      SELECT 1 FROM ambiguous_run_keys a
      WHERE a.sync_run_id = st.sync_run_id
        AND a.source_id = st.source_id
        AND a.external_key = st.external_key
  );

-- A legacy row has a generated version ID based on its own row ID, but its
-- origin/fidelity explicitly says it was reconstructed from staging.
INSERT INTO public.source_record_versions (
    id, source_id, source_record_id, sync_run_id, source_row_number,
    raw_headers, raw_values, raw_hash, hash_algorithm, value_render_option, schema_version,
    capture_origin, fidelity_status, observed_at, metadata
)
SELECT st.id, st.source_id, st.source_record_id, st.sync_run_id, st.source_row_number,
       NULL, st.raw_data,
       md5(st.raw_data::TEXT),
       'md5-jsonb-text-legacy-v1', NULL, NULL,
       'legacy_staging_reconstruction', 'incomplete',
       COALESCE(r.completed_at, r.started_at, st.created_at),
       jsonb_build_object(
           'legacy_status', st.status,
           'headers_available', FALSE,
           'raw_values_are_original_sheet_snapshot', FALSE
       )
FROM public.staged_records st
JOIN public.sync_runs r ON r.id = st.sync_run_id AND r.source_id = st.source_id
WHERE st.source_record_id IS NOT NULL
  AND NOT EXISTS (
      SELECT 1 FROM public.staged_record_events e
      WHERE e.staged_record_id = st.id
        AND e.event_type = 'legacy_identity_unresolved'
  )
ON CONFLICT (sync_run_id, source_record_id) DO NOTHING;

UPDATE public.staged_records st
SET source_record_version_id = st.id
WHERE st.source_record_id IS NOT NULL
  AND EXISTS (SELECT 1 FROM public.source_record_versions v WHERE v.id = st.id);

-- Conservative legacy status mapping. No row is assigned `ready`.
UPDATE public.staged_records st
SET review_status = CASE
    WHEN st.status = 'pending' THEN 'pending'
    WHEN st.status = 'valid' THEN 'pending'
    WHEN st.status IN ('matched', 'rejected') THEN 'needs_review'
    WHEN st.status = 'imported'
         AND st.source_record_id IS NOT NULL
         AND st.matched_debate_id IS NOT NULL
         AND EXISTS (
             SELECT 1
             FROM public.source_records sr
             JOIN public.debates d ON d.id = st.matched_debate_id
             WHERE sr.id = st.source_record_id
               AND sr.source_id = st.source_id
               AND sr.debate_id = st.matched_debate_id
         ) THEN 'imported'
    WHEN st.status = 'imported' THEN 'needs_review'
    ELSE 'needs_review'
END,
    import_provenance = CASE
        WHEN st.status = 'imported'
         AND st.source_record_id IS NOT NULL
         AND st.source_record_version_id IS NOT NULL
         AND st.matched_debate_id IS NOT NULL
         AND EXISTS (
             SELECT 1
             FROM public.source_records sr
             JOIN public.debates d ON d.id = st.matched_debate_id
             WHERE sr.id = st.source_record_id
               AND sr.source_id = st.source_id
               AND sr.debate_id = st.matched_debate_id
         ) THEN 'historical_verified'
        ELSE NULL
    END;

-- Unresolved identities cannot be approved or imported.
UPDATE public.staged_records st
SET review_status = 'needs_review',
    import_provenance = NULL
WHERE st.source_record_id IS NULL OR st.source_record_version_id IS NULL;

-- One latest safely resolved historical card is current per source_record.
WITH ranked AS (
    SELECT st.id,
           row_number() OVER (
               PARTITION BY st.source_record_id
               ORDER BY r.completed_at DESC NULLS LAST,
                        r.started_at DESC,
                        st.created_at DESC,
                        st.id DESC
           ) AS occurrence_rank
    FROM public.staged_records st
    JOIN public.sync_runs r ON r.id = st.sync_run_id AND r.source_id = st.source_id
    WHERE st.source_record_id IS NOT NULL
      AND st.source_record_version_id IS NOT NULL
)
UPDATE public.staged_records st
SET is_current = (ranked.occurrence_rank = 1)
FROM ranked
WHERE st.id = ranked.id;

-- Unresolved legacy observations remain visible as individual review cards;
-- no source identity is fabricated to group them.
UPDATE public.staged_records
SET is_current = TRUE,
    review_status = 'needs_review'
WHERE source_record_id IS NULL
  AND source_record_version_id IS NULL;

DO $legacy_current_card_assert$
BEGIN
    IF EXISTS (
        SELECT st.source_record_id
        FROM public.staged_records st
        WHERE st.source_record_id IS NOT NULL
        GROUP BY st.source_record_id
        HAVING count(*) FILTER (WHERE st.is_current) <> 1
    ) THEN
        RAISE EXCEPTION 'Staging migration backfill failed: a resolved source record with historical cards does not have exactly one current card; review identity/version conflicts before retrying';
    END IF;
END;
$legacy_current_card_assert$;

-- Do not let a later pending observation erase an older imported decision.
-- Legacy versions are reconstructed/incomplete, so equal hashes cannot prove
-- that the source content stayed unchanged after the canonical import.
UPDATE public.staged_records current_card
SET review_status = 'needs_review',
    import_provenance = NULL
FROM public.source_records sr
WHERE current_card.is_current
  AND current_card.source_record_id = sr.id
  AND current_card.source_id = sr.source_id
  AND (
      sr.debate_id IS NOT NULL
      OR EXISTS (
          SELECT 1
          FROM public.staged_records prior_card
          WHERE prior_card.source_record_id = current_card.source_record_id
            AND prior_card.source_id = current_card.source_id
            AND prior_card.status = 'imported'
      )
  )
  AND NOT (
      current_card.status = 'imported'
      AND current_card.review_status = 'imported'
      AND current_card.matched_debate_id IS NOT NULL
      AND current_card.matched_debate_id = sr.debate_id
  );

-- Preserve legacy state mapping and identity/fidelity decisions as event history.
INSERT INTO public.staged_record_events (
    source_id, source_record_id, staged_record_id, source_record_version_id,
    sync_run_id, event_type, actor_label, review_status_before,
    review_status_after, details
)
SELECT st.source_id, st.source_record_id, st.id, st.source_record_version_id,
       st.sync_run_id,
       CASE
           WHEN st.source_record_id IS NULL OR st.source_record_version_id IS NULL
               THEN 'legacy_identity_unresolved'
           WHEN st.is_current AND st.review_status = 'needs_review'
                AND (sr.debate_id IS NOT NULL OR EXISTS (
                    SELECT 1 FROM public.staged_records prior_card
                    WHERE prior_card.source_record_id = st.source_record_id
                      AND prior_card.source_id = st.source_id
                      AND prior_card.status = 'imported'
                ))
               THEN 'historical_import_requires_review'
           ELSE 'legacy_state_mapped'
       END,
       'migration:20261130120000', NULL, st.review_status,
       jsonb_build_object(
           'legacy_status', st.status,
           'import_provenance', st.import_provenance,
           'legacy_external_key', st.external_key,
           'source_record_canonical_debate_id', sr.debate_id,
           'identity_resolved', st.source_record_id IS NOT NULL,
           'version_fidelity', CASE WHEN st.source_record_version_id IS NULL
                                    THEN 'none' ELSE 'incomplete_staging_reconstruction' END,
           'resolution_reason', CASE
               WHEN st.external_key IS NULL OR btrim(st.external_key) = '' THEN 'external_key_null_or_empty'
               WHEN st.external_key ~* '^(row|line|index)?[:_-]?[0-9]+$'
                    OR st.external_key = COALESCE(st.source_row_number::TEXT, '') THEN 'external_key_may_be_row_number'
               WHEN st.source_record_id IS NULL THEN 'no_exact_persisted_source_record_match_or_duplicate_in_run'
               WHEN st.source_record_version_id IS NULL THEN 'version_not_safely_reconstructed'
               ELSE 'exact_persisted_source_record_key'
           END
       )
FROM public.staged_records st
LEFT JOIN public.source_records sr
       ON sr.id = st.source_record_id AND sr.source_id = st.source_id;

-- Seed last-seen run only from legacy staged observations that safely resolved.
WITH last_observation AS (
    SELECT DISTINCT ON (st.source_record_id)
           st.source_record_id, st.source_id, st.sync_run_id
    FROM public.staged_records st
    JOIN public.sync_runs r ON r.id = st.sync_run_id AND r.source_id = st.source_id
    WHERE st.source_record_id IS NOT NULL
      AND st.source_record_version_id IS NOT NULL
    ORDER BY st.source_record_id,
             r.completed_at DESC NULLS LAST,
             r.started_at DESC,
             st.created_at DESC,
             st.id DESC
)
UPDATE public.source_records sr
SET last_seen_run_id = o.sync_run_id,
    presence_status = 'present'
FROM last_observation o
WHERE sr.id = o.source_record_id
  AND sr.source_id = o.source_id
  AND sr.last_seen_run_id IS NULL;

-- Add staged-record relationships after legacy rows have been conservatively linked.
DO $staged_fks$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.staged_records'::regclass
          AND conname = 'staged_records_record_source_fk'
    ) THEN
        ALTER TABLE public.staged_records
            ADD CONSTRAINT staged_records_record_source_fk
            FOREIGN KEY (source_record_id, source_id)
            REFERENCES public.source_records (id, source_id) ON DELETE RESTRICT NOT VALID;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.staged_records'::regclass
          AND conname = 'staged_records_version_pointer_fk'
    ) THEN
        ALTER TABLE public.staged_records
            ADD CONSTRAINT staged_records_version_pointer_fk
            FOREIGN KEY (source_record_version_id, source_id, sync_run_id, source_record_id)
            REFERENCES public.source_record_versions (id, source_id, sync_run_id, source_record_id)
            ON DELETE RESTRICT NOT VALID;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.staged_records'::regclass
          AND conname = 'staged_records_approved_version_fk'
    ) THEN
        ALTER TABLE public.staged_records
            ADD CONSTRAINT staged_records_approved_version_fk
            FOREIGN KEY (approved_version_id, source_id, sync_run_id, source_record_id)
            REFERENCES public.source_record_versions (id, source_id, sync_run_id, source_record_id)
            ON DELETE RESTRICT NOT VALID;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.staged_records'::regclass
          AND conname = 'staged_records_review_status_check'
    ) THEN
        ALTER TABLE public.staged_records
            ADD CONSTRAINT staged_records_review_status_check
            CHECK (review_status IN ('pending', 'ready', 'needs_review', 'excluded', 'imported')) NOT VALID;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.staged_records'::regclass
          AND conname = 'staged_records_current_identity_check'
    ) THEN
        ALTER TABLE public.staged_records
            ADD CONSTRAINT staged_records_current_identity_check
            CHECK (
                NOT is_current
                OR (source_record_id IS NOT NULL AND source_record_version_id IS NOT NULL)
                OR (source_record_id IS NULL AND source_record_version_id IS NULL AND review_status = 'needs_review')
            ) NOT VALID;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.staged_records'::regclass
          AND conname = 'staged_records_ready_approval_check'
    ) THEN
        ALTER TABLE public.staged_records
            ADD CONSTRAINT staged_records_ready_approval_check
            CHECK (
                review_status <> 'ready'
                OR (source_record_id IS NOT NULL
                    AND source_record_version_id IS NOT NULL
                    AND approved_version_id IS NOT NULL
                    AND approved_version_id = source_record_version_id
                    AND approved_hash IS NOT NULL
                    AND reviewed_by IS NOT NULL
                    AND reviewed_at IS NOT NULL)
            ) NOT VALID;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.staged_records'::regclass
          AND conname = 'staged_records_imported_identity_check'
    ) THEN
        ALTER TABLE public.staged_records
            ADD CONSTRAINT staged_records_imported_identity_check
            CHECK (
                review_status <> 'imported'
                OR (source_record_id IS NOT NULL AND matched_debate_id IS NOT NULL)
            ) NOT VALID;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.staged_records'::regclass
          AND conname = 'staged_records_import_provenance_check'
    ) THEN
        ALTER TABLE public.staged_records
            ADD CONSTRAINT staged_records_import_provenance_check
            CHECK (
                (review_status = 'imported'
                    AND import_provenance IS NOT NULL
                    AND import_provenance IN ('historical_verified', 'modern'))
                OR (review_status <> 'imported' AND import_provenance IS NULL)
            ) NOT VALID;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.staged_records'::regclass
          AND conname = 'staged_records_exclusion_reason_check'
    ) THEN
        ALTER TABLE public.staged_records
            ADD CONSTRAINT staged_records_exclusion_reason_check
            CHECK (review_status <> 'excluded' OR COALESCE(length(btrim(exclusion_reason)) > 0, FALSE)) NOT VALID;
    END IF;
END;
$staged_fks$;

CREATE UNIQUE INDEX IF NOT EXISTS staged_records_one_current_per_source_record
    ON public.staged_records (source_record_id)
    WHERE is_current AND source_record_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS staged_records_current_review_idx
    ON public.staged_records (review_status, is_current);
CREATE INDEX IF NOT EXISTS staged_records_source_current_review_idx
    ON public.staged_records (source_id, review_status, is_current);

ALTER TABLE public.staged_records VALIDATE CONSTRAINT staged_records_record_source_fk;
ALTER TABLE public.staged_records VALIDATE CONSTRAINT staged_records_version_pointer_fk;
ALTER TABLE public.staged_records VALIDATE CONSTRAINT staged_records_approved_version_fk;
ALTER TABLE public.staged_records VALIDATE CONSTRAINT staged_records_review_status_check;
ALTER TABLE public.staged_records VALIDATE CONSTRAINT staged_records_current_identity_check;
ALTER TABLE public.staged_records VALIDATE CONSTRAINT staged_records_ready_approval_check;
ALTER TABLE public.staged_records VALIDATE CONSTRAINT staged_records_imported_identity_check;
ALTER TABLE public.staged_records VALIDATE CONSTRAINT staged_records_import_provenance_check;
ALTER TABLE public.staged_records VALIDATE CONSTRAINT staged_records_exclusion_reason_check;

-- Events may point to unresolved cards: source_record_id/version can be NULL.
DO $event_fks$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.staged_record_events'::regclass
          AND conname = 'staged_record_events_run_source_fk'
    ) THEN
        ALTER TABLE public.staged_record_events
            ADD CONSTRAINT staged_record_events_run_source_fk
            FOREIGN KEY (sync_run_id, source_id)
            REFERENCES public.sync_runs (id, source_id) ON DELETE RESTRICT NOT VALID;
    END IF;
END;
$event_fks$;
ALTER TABLE public.staged_record_events VALIDATE CONSTRAINT staged_record_events_run_source_fk;

-- Freeze versions and event history. Closed staged cards permit only the one-way
-- current -> historical transition, with no other data edits in that statement.
CREATE OR REPLACE FUNCTION public.reject_immutable_staging_history_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $immutable$
BEGIN
    RAISE EXCEPTION 'Staging history rows are immutable';
END;
$immutable$;

CREATE OR REPLACE FUNCTION public.protect_source_record_identity()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $source_identity$
BEGIN
    IF NEW.source_id IS DISTINCT FROM OLD.source_id
       OR NEW.external_key IS DISTINCT FROM OLD.external_key THEN
        RAISE EXCEPTION 'A source record identity is immutable; create a new source record instead';
    END IF;
    RETURN NEW;
END;
$source_identity$;

CREATE OR REPLACE FUNCTION public.protect_source_presence_transition()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $source_presence_guard$
BEGIN
    IF NEW.presence_status IS NOT DISTINCT FROM OLD.presence_status THEN
        IF NEW.presence_changed_run_id IS DISTINCT FROM OLD.presence_changed_run_id
           OR NEW.first_missing_run_id IS DISTINCT FROM OLD.first_missing_run_id THEN
            RAISE EXCEPTION 'Presence run metadata can change only with a presence transition';
        END IF;
        RETURN NEW;
    END IF;

    IF NEW.presence_changed_run_id IS NULL THEN
        RAISE EXCEPTION 'Every presence transition must reference the run that produced it';
    END IF;

    IF NEW.presence_status = 'missing' THEN
        IF OLD.first_missing_run_id IS NULL THEN
            NEW.first_missing_run_id := NEW.presence_changed_run_id;
        ELSIF NEW.first_missing_run_id IS DISTINCT FROM OLD.first_missing_run_id THEN
            RAISE EXCEPTION 'The first missing run is historical and cannot be overwritten';
        END IF;
    ELSIF NEW.first_missing_run_id IS DISTINCT FROM OLD.first_missing_run_id THEN
        RAISE EXCEPTION 'Reappearance must preserve the first missing run';
    END IF;

    RETURN NEW;
END;
$source_presence_guard$;

CREATE OR REPLACE FUNCTION public.protect_staged_record_card()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $staged_card$
DECLARE
    record_presence TEXT;
    record_external_key TEXT;
    record_debate_id UUID;
    version_raw_hash TEXT;
    material_changed BOOLEAN;
    payload_changed BOOLEAN;
    approval_changed BOOLEAN;
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NOT NEW.is_current THEN
            RAISE EXCEPTION 'New staged record cards must be current';
        END IF;
        IF NEW.review_status IN ('ready', 'imported') THEN
            RAISE EXCEPTION 'A new card must be reviewed before approval or import';
        END IF;
        IF NEW.source_record_id IS NOT NULL
           AND NEW.review_status <> 'needs_review'
           AND (
               EXISTS (
                   SELECT 1
                   FROM public.staged_records prior
                   WHERE prior.source_record_id = NEW.source_record_id
                     AND prior.source_id = NEW.source_id
                     AND prior.review_status IN ('ready', 'excluded', 'imported')
               )
               OR EXISTS (
                   SELECT 1
                   FROM public.source_records sr
                   WHERE sr.id = NEW.source_record_id
                     AND sr.source_id = NEW.source_id
                     AND sr.debate_id IS NOT NULL
               )
           ) THEN
            RAISE EXCEPTION 'A new card following a prior approval, exclusion, import, or canonical link requires review';
        END IF;
        approval_changed := NEW.review_status = 'ready';
    ELSIF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'Staged record history cannot be deleted';
    ELSE
        IF NOT OLD.is_current THEN
            RAISE EXCEPTION 'Closed staged record cards are immutable';
        END IF;

        IF NEW.source_id IS DISTINCT FROM OLD.source_id
           OR NEW.sync_run_id IS DISTINCT FROM OLD.sync_run_id
           OR NEW.source_record_id IS DISTINCT FROM OLD.source_record_id
           OR NEW.source_record_version_id IS DISTINCT FROM OLD.source_record_version_id
           OR NEW.source_row_number IS DISTINCT FROM OLD.source_row_number
           OR NEW.external_key IS DISTINCT FROM OLD.external_key
           OR NEW.raw_data IS DISTINCT FROM OLD.raw_data
           OR NEW.status IS DISTINCT FROM OLD.status
           OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
            RAISE EXCEPTION 'A staged card is bound to its original source identity and version; close it and create a new card';
        END IF;

        IF NOT NEW.is_current THEN
            IF (to_jsonb(NEW) - 'is_current' - 'updated_at')
               IS DISTINCT FROM (to_jsonb(OLD) - 'is_current' - 'updated_at') THEN
                RAISE EXCEPTION 'Closing a current card may only change is_current; updated_at is system-maintained';
            END IF;
            RETURN NEW;
        END IF;

        IF OLD.review_status = 'imported' THEN
            RAISE EXCEPTION 'An imported card is immutable; only closing it as historical is allowed';
        END IF;

        IF OLD.import_provenance IS DISTINCT FROM NEW.import_provenance
           AND NOT (OLD.review_status = 'ready'
                    AND NEW.review_status = 'imported'
                    AND OLD.import_provenance IS NULL
                    AND NEW.import_provenance = 'modern') THEN
            RAISE EXCEPTION 'Import provenance is immutable except during the approved modern import transition';
        END IF;

        payload_changed :=
            NEW.parsed_data IS DISTINCT FROM OLD.parsed_data
            OR NEW.manual_overrides IS DISTINCT FROM OLD.manual_overrides
            OR NEW.normalized_data IS DISTINCT FROM OLD.normalized_data
            OR NEW.validation_errors IS DISTINCT FROM OLD.validation_errors
            OR NEW.validation_warnings IS DISTINCT FROM OLD.validation_warnings
            OR NEW.exclusion_reason IS DISTINCT FROM OLD.exclusion_reason;
        material_changed := payload_changed
            OR NEW.matched_debate_id IS DISTINCT FROM OLD.matched_debate_id;
        approval_changed :=
            OLD.review_status IS DISTINCT FROM NEW.review_status
            OR OLD.approved_version_id IS DISTINCT FROM NEW.approved_version_id
            OR OLD.approved_hash IS DISTINCT FROM NEW.approved_hash
            OR OLD.reviewed_by IS DISTINCT FROM NEW.reviewed_by
            OR OLD.reviewed_at IS DISTINCT FROM NEW.reviewed_at;

        IF OLD.review_status = 'ready'
           AND NEW.review_status = 'ready'
           AND (OLD.approved_version_id IS DISTINCT FROM NEW.approved_version_id
                OR OLD.approved_hash IS DISTINCT FROM NEW.approved_hash
                OR OLD.reviewed_by IS DISTINCT FROM NEW.reviewed_by
                OR OLD.reviewed_at IS DISTINCT FROM NEW.reviewed_at) THEN
            RAISE EXCEPTION 'Approval metadata cannot be rewritten while a card remains ready';
        END IF;

        IF OLD.review_status = 'ready'
           AND NEW.review_status IN ('ready', 'imported')
           AND (payload_changed
                OR (NEW.review_status = 'ready' AND material_changed)) THEN
            RAISE EXCEPTION 'Changing an approved payload invalidates approval; review it in a separate step';
        END IF;

        IF OLD.review_status = 'ready'
           AND NEW.review_status NOT IN ('ready', 'imported') THEN
            NEW.approved_version_id := NULL;
            NEW.approved_hash := NULL;
            NEW.reviewed_by := NULL;
            NEW.reviewed_at := NULL;
        END IF;

        IF NEW.review_status = 'imported'
           AND (OLD.review_status IS DISTINCT FROM 'ready'
                OR NEW.import_provenance IS DISTINCT FROM 'modern') THEN
            RAISE EXCEPTION 'A modern import must transition from ready with modern provenance';
        END IF;

        IF NEW.review_status = 'imported'
           AND (NEW.approved_version_id IS DISTINCT FROM OLD.approved_version_id
                OR NEW.approved_hash IS DISTINCT FROM OLD.approved_hash
                OR NEW.reviewed_by IS DISTINCT FROM OLD.reviewed_by
                OR NEW.reviewed_at IS DISTINCT FROM OLD.reviewed_at) THEN
            RAISE EXCEPTION 'A modern import must preserve the exact approval that made the card ready';
        END IF;

        IF NEW.review_status = 'imported'
           AND OLD.matched_debate_id IS NOT NULL
           AND OLD.matched_debate_id IS DISTINCT FROM NEW.matched_debate_id THEN
            RAISE EXCEPTION 'An import cannot silently replace a reviewed canonical match';
        END IF;
    END IF;

    IF NEW.review_status NOT IN ('ready', 'imported')
       AND (NEW.approved_version_id IS NOT NULL
            OR NEW.approved_hash IS NOT NULL
            OR NEW.reviewed_by IS NOT NULL
            OR NEW.reviewed_at IS NOT NULL) THEN
        RAISE EXCEPTION 'Unapproved review states cannot retain approval metadata';
    END IF;

    IF NEW.review_status = 'imported'
       AND NEW.import_provenance = 'historical_verified' THEN
        RAISE EXCEPTION 'Historical import provenance can only be assigned by the migration backfill';
    END IF;

    IF NEW.review_status IN ('ready', 'imported') THEN
        IF NEW.source_record_id IS NULL
           OR NEW.source_record_version_id IS NULL
           OR NEW.approved_version_id IS DISTINCT FROM NEW.source_record_version_id
           OR NEW.approved_hash IS NULL
           OR NEW.reviewed_by IS NULL
           OR NEW.reviewed_at IS NULL THEN
            RAISE EXCEPTION 'Approval must reference the current source version and include reviewer metadata';
        END IF;

        SELECT sr.presence_status, sr.external_key, sr.debate_id, v.raw_hash
        INTO record_presence, record_external_key, record_debate_id, version_raw_hash
        FROM public.source_records sr
        JOIN public.source_record_versions v
          ON v.source_record_id = sr.id
         AND v.source_id = sr.source_id
        WHERE sr.id = NEW.source_record_id
          AND sr.source_id = NEW.source_id
          AND v.id = NEW.source_record_version_id
          AND v.sync_run_id = NEW.sync_run_id
        FOR UPDATE OF sr;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'The approved version does not belong to this source record and sync run';
        END IF;
        IF NEW.external_key IS DISTINCT FROM record_external_key
           OR btrim(record_external_key) = ''
           OR record_external_key ~* '^(row|line|index)?[:_-]?[0-9]+$'
           OR (NEW.source_row_number IS NOT NULL AND record_external_key = NEW.source_row_number::TEXT) THEN
            RAISE EXCEPTION 'Approval requires an unambiguous persisted source identity';
        END IF;
        IF EXISTS (
            SELECT 1
            FROM public.staged_records duplicate
            WHERE duplicate.source_id = NEW.source_id
              AND duplicate.sync_run_id = NEW.sync_run_id
              AND duplicate.external_key = NEW.external_key
              AND duplicate.id <> NEW.id
        ) THEN
            RAISE EXCEPTION 'Approval is forbidden while this source key has duplicate occurrences in the run';
        END IF;
        IF NEW.approved_hash IS DISTINCT FROM version_raw_hash THEN
            RAISE EXCEPTION 'approved_hash must equal source_record_versions.raw_hash for the approved version';
        END IF;

        IF NEW.is_current AND record_presence <> 'present'
           AND (NEW.review_status = 'imported' OR approval_changed) THEN
            RAISE EXCEPTION 'A missing source record cannot be approved or imported';
        END IF;

        IF NEW.review_status = 'imported'
           AND (NEW.import_provenance IS DISTINCT FROM 'modern'
                OR NEW.is_current IS DISTINCT FROM TRUE
                OR record_presence <> 'present'
                OR NEW.matched_debate_id IS NULL
                OR NEW.matched_debate_id IS DISTINCT FROM record_debate_id) THEN
            RAISE EXCEPTION 'Import requires a current ready card, present source, and verified canonical link';
        END IF;
    END IF;

    RETURN NEW;
END;
$staged_card$;

CREATE OR REPLACE FUNCTION public.assert_source_record_has_current_card(p_source_record_id UUID)
RETURNS VOID
LANGUAGE plpgsql
AS $current_card_assert$
DECLARE
    card_count BIGINT;
    current_count BIGINT;
BEGIN
    IF p_source_record_id IS NULL THEN
        RETURN;
    END IF;
    SELECT count(*), count(*) FILTER (WHERE is_current)
    INTO card_count, current_count
    FROM public.staged_records
    WHERE source_record_id = p_source_record_id;

    IF card_count > 0 AND current_count <> 1 THEN
        RAISE EXCEPTION 'Source record % must have exactly one current staged card at transaction end', p_source_record_id;
    END IF;
END;
$current_card_assert$;

CREATE OR REPLACE FUNCTION public.enforce_source_record_current_card()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $current_card_trigger$
BEGIN
    IF TG_OP = 'DELETE' THEN
        PERFORM public.assert_source_record_has_current_card(OLD.source_record_id);
    ELSE
        PERFORM public.assert_source_record_has_current_card(NEW.source_record_id);
        IF TG_OP = 'UPDATE' AND OLD.source_record_id IS DISTINCT FROM NEW.source_record_id THEN
            PERFORM public.assert_source_record_has_current_card(OLD.source_record_id);
        END IF;
    END IF;
    RETURN NULL;
END;
$current_card_trigger$;

CREATE OR REPLACE FUNCTION public.record_staged_card_event()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $staged_card_event$
DECLARE
    event_kind TEXT;
    event_presence TEXT;
BEGIN
    IF TG_OP = 'INSERT' THEN
        event_kind := 'card_created';
        SELECT presence_status INTO event_presence
        FROM public.source_records
        WHERE id = NEW.source_record_id AND source_id = NEW.source_id;

        INSERT INTO public.staged_record_events (
            source_id, source_record_id, staged_record_id, source_record_version_id,
            sync_run_id, event_type, actor_label, review_status_after,
            presence_status_after, details
        ) VALUES (
            NEW.source_id, NEW.source_record_id, NEW.id, NEW.source_record_version_id,
            NEW.sync_run_id, event_kind, session_user, NEW.review_status,
            event_presence,
            jsonb_build_object('is_current', NEW.is_current)
        );
        RETURN NULL;
    END IF;

    IF OLD.is_current AND NOT NEW.is_current THEN
        event_kind := 'card_closed';
    ELSIF OLD.review_status = 'ready' AND NEW.review_status = 'imported' THEN
        event_kind := 'modern_import_completed';
    ELSIF OLD.review_status IS DISTINCT FROM NEW.review_status THEN
        event_kind := 'review_status_changed';
    ELSIF OLD.manual_overrides IS DISTINCT FROM NEW.manual_overrides THEN
        event_kind := 'manual_overrides_changed';
    ELSIF OLD.parsed_data IS DISTINCT FROM NEW.parsed_data
       OR OLD.normalized_data IS DISTINCT FROM NEW.normalized_data
       OR OLD.validation_errors IS DISTINCT FROM NEW.validation_errors
       OR OLD.validation_warnings IS DISTINCT FROM NEW.validation_warnings THEN
        event_kind := 'parsed_data_changed';
    ELSE
        RETURN NULL;
    END IF;

    SELECT presence_status INTO event_presence
    FROM public.source_records
    WHERE id = NEW.source_record_id AND source_id = NEW.source_id;

    INSERT INTO public.staged_record_events (
        source_id, source_record_id, staged_record_id, source_record_version_id,
        sync_run_id, event_type, actor_label,
        review_status_before, review_status_after,
        presence_status_before, presence_status_after, details
    ) VALUES (
        NEW.source_id, NEW.source_record_id, NEW.id, NEW.source_record_version_id,
        NEW.sync_run_id, event_kind, session_user,
        OLD.review_status, NEW.review_status,
        event_presence, event_presence,
        jsonb_build_object(
            'approved_version_id_before', OLD.approved_version_id,
            'approved_hash_before', OLD.approved_hash,
            'approved_version_id_after', NEW.approved_version_id,
            'approved_hash_after', NEW.approved_hash,
            'import_provenance_before', OLD.import_provenance,
            'import_provenance_after', NEW.import_provenance,
            'reviewed_by_before', OLD.reviewed_by,
            'reviewed_by_after', NEW.reviewed_by,
            'reviewed_at_before', OLD.reviewed_at,
            'reviewed_at_after', NEW.reviewed_at,
            'manual_overrides_before', OLD.manual_overrides,
            'manual_overrides_after', NEW.manual_overrides,
            'parsed_data_before', OLD.parsed_data,
            'parsed_data_after', NEW.parsed_data,
            'normalized_data_before', OLD.normalized_data,
            'normalized_data_after', NEW.normalized_data,
            'validation_errors_before', OLD.validation_errors,
            'validation_errors_after', NEW.validation_errors,
            'validation_warnings_before', OLD.validation_warnings,
            'validation_warnings_after', NEW.validation_warnings,
            'matched_debate_id_before', OLD.matched_debate_id,
            'matched_debate_id_after', NEW.matched_debate_id,
            'exclusion_reason_before', OLD.exclusion_reason,
            'exclusion_reason_after', NEW.exclusion_reason,
            'is_current_before', OLD.is_current,
            'is_current_after', NEW.is_current
        )
    );
    RETURN NULL;
END;
$staged_card_event$;

CREATE OR REPLACE FUNCTION public.record_source_version_event()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $source_version_event$
DECLARE
    event_presence TEXT;
BEGIN
    SELECT presence_status INTO event_presence
    FROM public.source_records
    WHERE id = NEW.source_record_id AND source_id = NEW.source_id;

    INSERT INTO public.staged_record_events (
        source_id, source_record_id, source_record_version_id, sync_run_id,
        event_type, actor_label, presence_status_after, details
    ) VALUES (
        NEW.source_id, NEW.source_record_id, NEW.id, NEW.sync_run_id,
        'source_version_observed', session_user, event_presence,
        jsonb_build_object(
            'raw_hash', NEW.raw_hash,
            'capture_origin', NEW.capture_origin,
            'fidelity_status', NEW.fidelity_status,
            'source_row_number', NEW.source_row_number
        )
    );
    RETURN NULL;
END;
$source_version_event$;

CREATE OR REPLACE FUNCTION public.record_source_presence_event()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $source_presence_event$
DECLARE
    event_run_id UUID;
    event_kind TEXT;
BEGIN
    IF NEW.presence_status IS NOT DISTINCT FROM OLD.presence_status THEN
        RETURN NULL;
    END IF;

    event_kind := CASE NEW.presence_status
        WHEN 'missing' THEN 'source_missing'
        ELSE 'source_reappeared'
    END;
    event_run_id := NEW.presence_changed_run_id;

    INSERT INTO public.staged_record_events (
        source_id, source_record_id, sync_run_id, event_type, actor_label,
        occurred_at, presence_status_before, presence_status_after, details
    ) VALUES (
        NEW.source_id, NEW.id, event_run_id, event_kind, session_user,
        now(), OLD.presence_status, NEW.presence_status,
        jsonb_build_object(
            'source_row_number', NEW.source_row_number,
            'first_missing_run_id', NEW.first_missing_run_id,
            'presence_changed_run_id', NEW.presence_changed_run_id
        )
    );
    RETURN NULL;
END;
$source_presence_event$;

DROP TRIGGER IF EXISTS source_record_versions_immutable ON public.source_record_versions;
CREATE TRIGGER source_record_versions_immutable
BEFORE UPDATE OR DELETE ON public.source_record_versions
FOR EACH ROW EXECUTE FUNCTION public.reject_immutable_staging_history_mutation();

DROP TRIGGER IF EXISTS staged_record_events_immutable ON public.staged_record_events;
CREATE TRIGGER staged_record_events_immutable
BEFORE UPDATE OR DELETE ON public.staged_record_events
FOR EACH ROW EXECUTE FUNCTION public.reject_immutable_staging_history_mutation();

DROP TRIGGER IF EXISTS staged_records_closed_card_immutable ON public.staged_records;
CREATE TRIGGER staged_records_closed_card_immutable
BEFORE INSERT OR UPDATE OR DELETE ON public.staged_records
FOR EACH ROW EXECUTE FUNCTION public.protect_staged_record_card();

DROP TRIGGER IF EXISTS source_records_identity_immutable ON public.source_records;
CREATE TRIGGER source_records_identity_immutable
BEFORE UPDATE ON public.source_records
FOR EACH ROW EXECUTE FUNCTION public.protect_source_record_identity();

DROP TRIGGER IF EXISTS source_records_presence_transition_guard ON public.source_records;
CREATE TRIGGER source_records_presence_transition_guard
BEFORE UPDATE OF presence_status, presence_changed_run_id, first_missing_run_id
ON public.source_records
FOR EACH ROW EXECUTE FUNCTION public.protect_source_presence_transition();

DROP TRIGGER IF EXISTS staged_records_current_card_deferred ON public.staged_records;
CREATE CONSTRAINT TRIGGER staged_records_current_card_deferred
AFTER INSERT OR UPDATE OR DELETE ON public.staged_records
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION public.enforce_source_record_current_card();

DROP TRIGGER IF EXISTS staged_records_audit_event ON public.staged_records;
CREATE TRIGGER staged_records_audit_event
AFTER INSERT OR UPDATE ON public.staged_records
FOR EACH ROW EXECUTE FUNCTION public.record_staged_card_event();

DROP TRIGGER IF EXISTS source_record_versions_audit_event ON public.source_record_versions;
CREATE TRIGGER source_record_versions_audit_event
AFTER INSERT ON public.source_record_versions
FOR EACH ROW EXECUTE FUNCTION public.record_source_version_event();

DROP TRIGGER IF EXISTS source_records_presence_audit_event ON public.source_records;
CREATE TRIGGER source_records_presence_audit_event
AFTER UPDATE OF presence_status ON public.source_records
FOR EACH ROW EXECUTE FUNCTION public.record_source_presence_event();

-- Keep all source/staging tables private. A restricted operator role must be
-- provisioned separately after its required access has been reviewed.
ALTER TABLE public.sources ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_runs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.source_records ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.staged_records ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.source_record_versions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.staged_record_events ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.sources, public.sync_runs, public.source_records, public.staged_records,
    public.source_record_versions, public.staged_record_events
FROM PUBLIC, anon, authenticated;

REVOKE EXECUTE ON FUNCTION public.reject_immutable_staging_history_mutation() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.protect_source_record_identity() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.protect_source_presence_transition() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.protect_staged_record_card() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.assert_source_record_has_current_card(UUID) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.enforce_source_record_current_card() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.record_staged_card_event() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.record_source_version_event() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.record_source_presence_event() FROM PUBLIC, anon, authenticated;

COMMIT;
