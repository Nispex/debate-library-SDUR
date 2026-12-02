-- Debate Library: immutable capture, reconciliation, identity and authorization.
-- Additive migration. This file is versioned only; its presence does not imply
-- that it has been applied to any Supabase project.
--
-- No canonical table is altered or written by this migration. No operational
-- role is created and no staging permissions are granted here.

BEGIN;

-- Fail closed if the prior staging foundation is not present. This guards the
-- checked-in migration sequence, not the state of a remote database.
DO $preflight$
BEGIN
    IF to_regclass('public.sources') IS NULL
       OR to_regclass('public.sync_runs') IS NULL
       OR to_regclass('public.source_records') IS NULL
       OR to_regclass('public.source_record_versions') IS NULL
       OR to_regclass('public.staged_records') IS NULL
       OR to_regclass('public.staged_record_events') IS NULL THEN
        RAISE EXCEPTION 'Required staging foundation is absent; apply and verify the prior staging migration in an isolated database first';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.source_record_versions'::regclass
          AND conname = 'source_record_versions_run_record_unique'
    ) OR NOT EXISTS (
        SELECT 1 FROM pg_indexes
        WHERE schemaname = 'public' AND tablename = 'staged_records'
          AND indexname = 'staged_records_one_current_per_source_record'
    ) THEN
        RAISE EXCEPTION 'The prior staging foundation does not match the reviewed migration contract';
    END IF;
END;
$preflight$;

-- One-shot guard. In contrast to IF NOT EXISTS, this prevents a second run of
-- the new DDL/backfill-like bootstrap from silently accepting partial state.
DO $one_shot_guard$
BEGIN
    IF to_regclass('public.source_observations') IS NOT NULL
       OR to_regclass('public.source_observation_groups') IS NOT NULL
       OR to_regclass('public.source_observation_group_members') IS NOT NULL
       OR to_regclass('public.source_reconciliation_cases') IS NOT NULL
       OR to_regclass('public.source_reconciliation_case_events') IS NOT NULL
       OR to_regclass('public.source_identity_resolutions') IS NOT NULL
       OR to_regclass('public.source_observation_identity_current') IS NOT NULL
       OR to_regclass('public.source_baseline_revisions') IS NOT NULL
       OR to_regclass('public.source_sync_state') IS NOT NULL
       OR to_regclass('public.source_reconciliation_manifests') IS NOT NULL
       OR to_regclass('public.sync_authorizations') IS NOT NULL
       OR to_regclass('public.sync_authorization_applications') IS NOT NULL
       OR to_regclass('public.sync_authorization_scope_items') IS NOT NULL
       OR to_regclass('public.sync_authorization_application_items') IS NOT NULL
       OR EXISTS (
           SELECT 1 FROM information_schema.columns
           WHERE table_schema = 'public' AND (
               (table_name = 'sync_runs' AND column_name IN (
                   'capture_state', 'reconciliation_state', 'manifest_checksum',
                   'baseline_revision', 'snapshot_width', 'fencing_token'
               )) OR
               (table_name = 'source_record_versions' AND column_name IN (
                   'source_observation_id', 'identity_resolution_id'
               )) OR
               (table_name = 'staged_records' AND column_name IN ('reconciliation_case_id', 'source_observation_id')) OR
               (table_name = 'source_records' AND column_name IN (
                   'latest_version_id', 'created_from_observation_id', 'identity_provenance'
               ))
           )
       ) THEN
        RAISE EXCEPTION 'Migration 20261201143000 is already or partially present; inspect schema and migration history instead of rerunning';
    END IF;
END;
$one_shot_guard$;

-- Operational lifecycle is separate from approvals and their applications.
ALTER TABLE public.sync_runs
    ADD COLUMN capture_state TEXT NOT NULL DEFAULT 'not_started',
    ADD COLUMN reconciliation_state TEXT NOT NULL DEFAULT 'not_started',
    ADD COLUMN manifest_checksum TEXT,
    ADD COLUMN baseline_revision BIGINT,
    ADD COLUMN heartbeat_at TIMESTAMPTZ,
    ADD COLUMN captured_at TIMESTAMPTZ,
    ADD COLUMN reconciled_at TIMESTAMPTZ,
    ADD COLUMN snapshot_headers JSONB,
    ADD COLUMN snapshot_width INTEGER,
    ADD COLUMN schema_version INTEGER,
    ADD COLUMN render_option TEXT,
    ADD COLUMN snapshot_row_count INTEGER,
    ADD COLUMN fencing_token BIGINT;

ALTER TABLE public.sync_runs
    ADD CONSTRAINT sync_runs_capture_state_check
        CHECK (capture_state IN ('not_started', 'capturing', 'captured', 'failed')),
    ADD CONSTRAINT sync_runs_reconciliation_state_check
        CHECK (reconciliation_state IN ('not_started', 'pending', 'reconciled', 'failed')),
    ADD CONSTRAINT sync_runs_snapshot_metadata_check
        CHECK (
            (capture_state <> 'captured') OR
            (snapshot_checksum IS NOT NULL
             AND snapshot_headers IS NOT NULL
             AND jsonb_typeof(snapshot_headers) = 'array'
             AND snapshot_width IS NOT NULL
             AND jsonb_array_length(snapshot_headers) = snapshot_width
             AND snapshot_width > 0
             AND schema_version IS NOT NULL
             AND schema_version > 0
             AND render_option IS NOT NULL
             AND render_option = 'FORMATTED_VALUE'
             AND snapshot_checksum ~ '^[0-9a-f]{64}$'
             AND snapshot_row_count IS NOT NULL
             AND snapshot_row_count >= 0
             AND captured_at IS NOT NULL)
        ),
    ADD CONSTRAINT sync_runs_reconciliation_capture_check
        CHECK (reconciliation_state NOT IN ('pending', 'reconciled') OR capture_state = 'captured'),
    ADD CONSTRAINT sync_runs_reconciliation_manifest_check
        CHECK (reconciliation_state <> 'reconciled' OR (manifest_checksum IS NOT NULL AND baseline_revision IS NOT NULL AND reconciled_at IS NOT NULL)),
    ADD CONSTRAINT sync_runs_schema_version_check
        CHECK (schema_version IS NULL OR schema_version > 0),
    ADD CONSTRAINT sync_runs_snapshot_row_count_check
        CHECK (snapshot_row_count IS NULL OR snapshot_row_count >= 0),
    ADD CONSTRAINT sync_runs_snapshot_width_check
        CHECK (snapshot_width IS NULL OR snapshot_width > 0),
    ADD CONSTRAINT sync_runs_render_option_check
        CHECK (render_option IS NULL OR render_option = 'FORMATTED_VALUE'),
    ADD CONSTRAINT sync_runs_fencing_token_check
        CHECK (fencing_token IS NULL OR fencing_token > 0);

-- Per-source lock key is allocated uniquely by PostgreSQL, avoiding hash
-- collisions between sources. The CLI must hold pg_advisory_lock(lock_key) on
-- this same session throughout remote read and persistence.
CREATE TABLE public.source_sync_state (
    source_id UUID PRIMARY KEY REFERENCES public.sources(id) ON DELETE RESTRICT,
    lock_key BIGINT GENERATED ALWAYS AS IDENTITY UNIQUE,
    fencing_token BIGINT NOT NULL DEFAULT 0,
    lock_backend_pid INTEGER,
    current_baseline_revision BIGINT NOT NULL DEFAULT 0,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT source_sync_state_fencing_nonnegative CHECK (fencing_token >= 0),
    CONSTRAINT source_sync_state_pid_positive CHECK (lock_backend_pid IS NULL OR lock_backend_pid > 0),
    CONSTRAINT source_sync_state_revision_nonnegative CHECK (current_baseline_revision >= 0)
);

CREATE TABLE public.source_baseline_revisions (
    source_id UUID NOT NULL REFERENCES public.sources(id) ON DELETE RESTRICT,
    revision BIGINT NOT NULL,
    parent_revision BIGINT,
    revision_kind TEXT NOT NULL,
    manifest_id UUID,
    authorization_id UUID,
    application_id UUID,
    identity_resolution_id UUID,
    fencing_token BIGINT,
    actor_label TEXT NOT NULL,
    details JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (source_id, revision),
    UNIQUE (source_id, revision, manifest_id),
    UNIQUE (application_id),
    CONSTRAINT source_baseline_revision_positive CHECK (revision >= 0),
    CONSTRAINT source_baseline_parent_fk
        FOREIGN KEY (source_id, parent_revision)
        REFERENCES public.source_baseline_revisions (source_id, revision) ON DELETE RESTRICT,
    CONSTRAINT source_baseline_parent_check CHECK (
        (revision = 0 AND parent_revision IS NULL AND revision_kind = 'bootstrap') OR
        (revision > 0 AND parent_revision IS NOT NULL
         AND parent_revision = revision - 1 AND revision_kind <> 'bootstrap')
    ),
    CONSTRAINT source_baseline_kind_check CHECK (
        revision_kind IN ('bootstrap', 'reconciliation', 'sync_application', 'human_resolution', 'operator_correction')
    ),
    CONSTRAINT source_baseline_bootstrap_refs_check CHECK (
        revision <> 0 OR (manifest_id IS NULL AND authorization_id IS NULL AND application_id IS NULL AND identity_resolution_id IS NULL AND fencing_token IS NULL)
    ),
    CONSTRAINT source_baseline_fencing_check CHECK (
        (revision = 0 AND fencing_token IS NULL) OR
        (revision > 0 AND fencing_token IS NOT NULL AND fencing_token > 0)
    ),
    CONSTRAINT source_baseline_sync_refs_check CHECK (
        revision_kind <> 'sync_application' OR
        (manifest_id IS NOT NULL AND authorization_id IS NOT NULL AND application_id IS NOT NULL)
    ),
    CONSTRAINT source_baseline_reconciliation_refs_check CHECK (
        revision_kind <> 'reconciliation' OR
        (manifest_id IS NOT NULL AND authorization_id IS NULL
         AND application_id IS NULL AND identity_resolution_id IS NULL)
    ),
    CONSTRAINT source_baseline_human_ref_check CHECK (
        revision_kind <> 'human_resolution' OR identity_resolution_id IS NOT NULL
    ),
    CONSTRAINT source_baseline_operator_actor_check CHECK (length(btrim(actor_label)) > 0)
);

INSERT INTO public.source_baseline_revisions (
    source_id, revision, parent_revision, revision_kind, actor_label, details
)
SELECT id, 0, NULL, 'bootstrap', 'migration:20261201143000',
       jsonb_build_object('baseline', 'initialized; no legacy identity revision inferred')
FROM public.sources;

INSERT INTO public.source_sync_state (source_id, current_baseline_revision)
SELECT id, 0 FROM public.sources;

CREATE FUNCTION public.initialize_source_sync_state()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $initialize_source_state$
BEGIN
    INSERT INTO public.source_sync_state (source_id, current_baseline_revision)
    VALUES (NEW.id, 0);
    INSERT INTO public.source_baseline_revisions (
        source_id, revision, parent_revision, revision_kind, actor_label, details
    ) VALUES (
        NEW.id, 0, NULL, 'bootstrap', 'source_registry',
        jsonb_build_object('baseline', 'source registered after staging migration')
    );
    RETURN NEW;
END;
$initialize_source_state$;

CREATE TRIGGER sources_initialize_sync_state
AFTER INSERT ON public.sources
FOR EACH ROW EXECUTE FUNCTION public.initialize_source_sync_state();

ALTER TABLE public.source_sync_state
    ADD CONSTRAINT source_sync_state_current_revision_fk
    FOREIGN KEY (source_id, current_baseline_revision)
    REFERENCES public.source_baseline_revisions (source_id, revision)
    DEFERRABLE INITIALLY DEFERRED;

CREATE INDEX source_baseline_revisions_manifest_idx
    ON public.source_baseline_revisions (source_id, manifest_id, revision);

-- Every API row is retained independently of whether its identity is known.
-- Headers are repeated intentionally: each observation is a self-contained,
-- immutable capture record and remains interpretable if source schema changes.
CREATE TABLE public.source_observations (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    source_id UUID NOT NULL,
    sync_run_id UUID NOT NULL,
    source_row_number INTEGER NOT NULL,
    raw_headers JSONB NOT NULL,
    raw_values JSONB NOT NULL,
    row_width INTEGER NOT NULL,
    raw_hash TEXT NOT NULL,
    hash_algorithm TEXT NOT NULL DEFAULT 'sha256',
    serialization_schema TEXT NOT NULL,
    render_option TEXT NOT NULL,
    schema_version INTEGER NOT NULL,
    observed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT source_observations_run_source_fk
        FOREIGN KEY (sync_run_id, source_id)
        REFERENCES public.sync_runs (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT source_observations_run_row_unique UNIQUE (sync_run_id, source_row_number),
    CONSTRAINT source_observations_id_source_run_unique UNIQUE (id, source_id, sync_run_id),
    CONSTRAINT source_observations_id_source_unique UNIQUE (id, source_id),
    CONSTRAINT source_observations_row_positive CHECK (source_row_number > 0),
    CONSTRAINT source_observations_width_positive CHECK (row_width > 0),
    CONSTRAINT source_observations_arrays_check CHECK (
        jsonb_typeof(raw_headers) = 'array'
        AND jsonb_typeof(raw_values) = 'array'
        AND jsonb_array_length(raw_headers) = row_width
        AND jsonb_array_length(raw_values) = row_width
    ),
    CONSTRAINT source_observations_not_blank_check CHECK (
        jsonb_path_exists(raw_values, '$[*] ? (@ != "")')
    ),
    CONSTRAINT source_observations_string_cells_check CHECK (
        NOT jsonb_path_exists(raw_headers, '$[*] ? (@.type() != "string")')
        AND NOT jsonb_path_exists(raw_values, '$[*] ? (@.type() != "string")')
    ),
    CONSTRAINT source_observations_hash_algorithm_check CHECK (hash_algorithm = 'sha256'),
    CONSTRAINT source_observations_render_option_check CHECK (render_option = 'FORMATTED_VALUE'),
    CONSTRAINT source_observations_schema_version_check CHECK (schema_version > 0),
    CONSTRAINT source_observations_serialization_schema_check CHECK (length(btrim(serialization_schema)) > 0),
    CONSTRAINT source_observations_hash_check CHECK (raw_hash ~ '^[0-9a-f]{64}$')
);

CREATE INDEX source_observations_source_hash_idx
    ON public.source_observations (source_id, raw_hash);
CREATE INDEX source_observations_run_idx
    ON public.source_observations (sync_run_id, source_row_number);

CREATE TABLE public.source_reconciliation_manifests (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    source_id UUID NOT NULL,
    sync_run_id UUID NOT NULL UNIQUE,
    snapshot_checksum TEXT NOT NULL,
    baseline_revision BIGINT NOT NULL,
    baseline_revision_after_reconciliation BIGINT NOT NULL,
    manifest_checksum TEXT NOT NULL,
    result_counts JSONB NOT NULL,
    reconciliation_version TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT source_reconciliation_manifests_run_fk
        FOREIGN KEY (sync_run_id, source_id)
        REFERENCES public.sync_runs (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT source_reconciliation_manifests_revision_fk
        FOREIGN KEY (source_id, baseline_revision)
        REFERENCES public.source_baseline_revisions (source_id, revision) ON DELETE RESTRICT,
    CONSTRAINT source_reconciliation_manifests_result_revision_fk
        FOREIGN KEY (source_id, baseline_revision_after_reconciliation)
        REFERENCES public.source_baseline_revisions (source_id, revision)
        DEFERRABLE INITIALLY DEFERRED,
    CONSTRAINT source_reconciliation_manifests_id_source_run_unique UNIQUE (id, source_id, sync_run_id),
    CONSTRAINT source_reconciliation_manifests_id_source_unique UNIQUE (id, source_id),
    CONSTRAINT source_reconciliation_manifests_checksums_check CHECK (
        snapshot_checksum ~ '^[0-9a-f]{64}$' AND manifest_checksum ~ '^[0-9a-f]{64}$'
    ),
    CONSTRAINT source_reconciliation_manifests_counts_object CHECK (jsonb_typeof(result_counts) = 'object'),
    CONSTRAINT source_reconciliation_manifests_revision_step CHECK (
        baseline_revision_after_reconciliation IN (baseline_revision, baseline_revision + 1)
    ),
    CONSTRAINT source_reconciliation_manifests_version_check CHECK (length(btrim(reconciliation_version)) > 0)
);

ALTER TABLE public.sync_runs
    ADD CONSTRAINT sync_runs_baseline_revision_fk
    FOREIGN KEY (source_id, baseline_revision)
    REFERENCES public.source_baseline_revisions (source_id, revision) ON DELETE RESTRICT;

CREATE TABLE public.source_reconciliation_cases (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    source_id UUID NOT NULL REFERENCES public.sources(id) ON DELETE RESTRICT,
    case_key UUID NOT NULL DEFAULT gen_random_uuid(),
    case_fingerprint TEXT NOT NULL,
    state TEXT NOT NULL DEFAULT 'open',
    opened_run_id UUID NOT NULL,
    last_seen_run_id UUID NOT NULL,
    closed_run_id UUID,
    closed_at TIMESTAMPTZ,
    closed_by TEXT,
    resolution_summary JSONB,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT source_reconciliation_cases_key_unique UNIQUE (source_id, case_key),
    CONSTRAINT source_reconciliation_cases_id_source_unique UNIQUE (id, source_id),
    CONSTRAINT source_reconciliation_cases_opened_run_fk FOREIGN KEY (opened_run_id, source_id)
        REFERENCES public.sync_runs (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT source_reconciliation_cases_last_run_fk FOREIGN KEY (last_seen_run_id, source_id)
        REFERENCES public.sync_runs (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT source_reconciliation_cases_closed_run_fk FOREIGN KEY (closed_run_id, source_id)
        REFERENCES public.sync_runs (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT source_reconciliation_cases_state_check CHECK (state IN ('open', 'resolved', 'closed')),
    CONSTRAINT source_reconciliation_cases_fingerprint_check CHECK (length(btrim(case_fingerprint)) > 0),
    CONSTRAINT source_reconciliation_cases_closed_check CHECK (
        (state = 'open' AND closed_run_id IS NULL AND closed_at IS NULL AND closed_by IS NULL) OR
        (state <> 'open' AND closed_at IS NOT NULL AND closed_by IS NOT NULL
         AND length(btrim(closed_by)) > 0)
    )
);

CREATE UNIQUE INDEX source_reconciliation_cases_one_open_fingerprint
    ON public.source_reconciliation_cases (source_id, case_fingerprint)
    WHERE state = 'open';

CREATE TABLE public.source_observation_groups (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    source_id UUID NOT NULL,
    sync_run_id UUID NOT NULL,
    manifest_id UUID NOT NULL,
    result_key TEXT NOT NULL,
    result_kind TEXT NOT NULL,
    content_hash TEXT,
    previous_count INTEGER NOT NULL DEFAULT 0,
    current_count INTEGER NOT NULL DEFAULT 0,
    multiplicity_delta INTEGER NOT NULL DEFAULT 0,
    case_id UUID,
    evidence JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT source_observation_groups_manifest_fk
        FOREIGN KEY (manifest_id, source_id, sync_run_id)
        REFERENCES public.source_reconciliation_manifests (id, source_id, sync_run_id) ON DELETE RESTRICT,
    CONSTRAINT source_observation_groups_case_fk
        FOREIGN KEY (case_id, source_id)
        REFERENCES public.source_reconciliation_cases (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT source_observation_groups_run_key_unique UNIQUE (sync_run_id, result_key),
    CONSTRAINT source_observation_groups_id_source_run_unique UNIQUE (id, source_id, sync_run_id),
    CONSTRAINT source_observation_groups_kind_check CHECK (
        result_kind IN ('new', 'unchanged', 'modified_candidate', 'missing', 'reappeared', 'ambiguous')
    ),
    CONSTRAINT source_observation_groups_result_key_check CHECK (length(btrim(result_key)) > 0),
    CONSTRAINT source_observation_groups_counts_check CHECK (
        previous_count >= 0 AND current_count >= 0 AND multiplicity_delta = current_count - previous_count
    ),
    CONSTRAINT source_observation_groups_hash_check CHECK (content_hash IS NULL OR content_hash ~ '^[0-9a-f]{64}$'),
    CONSTRAINT source_observation_groups_evidence_check CHECK (jsonb_typeof(evidence) = 'object'),
    CONSTRAINT source_observation_groups_missing_case_check CHECK (
        (result_kind = 'missing' AND case_id IS NULL)
        OR (result_kind <> 'missing'
            AND (result_kind NOT IN ('ambiguous', 'modified_candidate') OR case_id IS NOT NULL))
    )
);

CREATE INDEX source_observation_groups_manifest_idx
    ON public.source_observation_groups (manifest_id, result_kind);
CREATE INDEX source_observation_groups_case_idx
    ON public.source_observation_groups (case_id, sync_run_id)
    WHERE case_id IS NOT NULL;

CREATE TABLE public.source_observation_group_members (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    source_id UUID NOT NULL,
    sync_run_id UUID NOT NULL,
    group_id UUID NOT NULL,
    observation_id UUID,
    observation_run_id UUID,
    source_record_id UUID,
    member_role TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT source_observation_group_members_group_fk
        FOREIGN KEY (group_id, source_id, sync_run_id)
        REFERENCES public.source_observation_groups (id, source_id, sync_run_id) ON DELETE RESTRICT,
    CONSTRAINT source_observation_group_members_observation_fk
        FOREIGN KEY (observation_id, source_id, observation_run_id)
        REFERENCES public.source_observations (id, source_id, sync_run_id) ON DELETE RESTRICT,
    CONSTRAINT source_observation_group_members_record_fk
        FOREIGN KEY (source_record_id, source_id)
        REFERENCES public.source_records (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT source_observation_group_members_subject_check CHECK (
        observation_id IS NOT NULL OR source_record_id IS NOT NULL
    ),
    CONSTRAINT source_observation_group_members_role_check CHECK (
        member_role IN ('current_observation', 'previous_observation', 'candidate_observation',
                        'previous_identity', 'candidate_identity')
    ),
    CONSTRAINT source_observation_group_members_observation_role_check CHECK (
        (member_role = 'current_observation' AND observation_id IS NOT NULL
            AND observation_run_id = sync_run_id AND source_record_id IS NULL)
        OR (member_role IN ('previous_observation', 'candidate_observation')
            AND observation_id IS NOT NULL AND observation_run_id IS NOT NULL
            AND observation_run_id <> sync_run_id AND source_record_id IS NULL)
        OR (member_role IN ('previous_identity', 'candidate_identity')
            AND source_record_id IS NOT NULL AND observation_id IS NULL
            AND observation_run_id IS NULL)
    ),
    CONSTRAINT source_observation_group_members_observation_unique UNIQUE (group_id, observation_id),
    CONSTRAINT source_observation_group_members_identity_unique UNIQUE (group_id, source_record_id, member_role)
);

CREATE INDEX source_observation_group_members_record_idx
    ON public.source_observation_group_members (source_record_id, group_id)
    WHERE source_record_id IS NOT NULL;
CREATE UNIQUE INDEX source_observation_one_reconciliation_result
    ON public.source_observation_group_members (observation_id)
    WHERE member_role = 'current_observation';

CREATE TABLE public.source_reconciliation_case_events (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    source_id UUID NOT NULL,
    case_id UUID NOT NULL,
    sync_run_id UUID,
    event_type TEXT NOT NULL,
    actor_label TEXT NOT NULL,
    evidence JSONB NOT NULL DEFAULT '{}'::jsonb,
    occurred_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT source_reconciliation_case_events_case_fk
        FOREIGN KEY (case_id, source_id)
        REFERENCES public.source_reconciliation_cases (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT source_reconciliation_case_events_run_fk
        FOREIGN KEY (sync_run_id, source_id)
        REFERENCES public.sync_runs (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT source_reconciliation_case_events_type_check CHECK (
        event_type IN ('case_opened', 'case_observed', 'case_resolved', 'case_closed', 'case_reopened_by_review')
    ),
    CONSTRAINT source_reconciliation_case_events_actor_check CHECK (length(btrim(actor_label)) > 0)
);

CREATE INDEX source_reconciliation_case_events_history_idx
    ON public.source_reconciliation_case_events (case_id, occurred_at DESC);

-- The original reconciliation result is immutable. Later human identity
-- resolutions append events and update only the current-assignment projection.
CREATE TABLE public.source_identity_resolutions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    source_id UUID NOT NULL,
    observation_id UUID NOT NULL,
    captured_sync_run_id UUID NOT NULL,
    resolved_in_sync_run_id UUID,
    source_record_id UUID,
    resolution_kind TEXT NOT NULL,
    supersedes_resolution_id UUID,
    actor_label TEXT NOT NULL,
    evidence JSONB NOT NULL,
    resolved_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT source_identity_resolutions_observation_fk
        FOREIGN KEY (observation_id, source_id, captured_sync_run_id)
        REFERENCES public.source_observations (id, source_id, sync_run_id) ON DELETE RESTRICT,
    CONSTRAINT source_identity_resolutions_record_fk
        FOREIGN KEY (source_record_id, source_id)
        REFERENCES public.source_records (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT source_identity_resolutions_resolution_run_fk
        FOREIGN KEY (resolved_in_sync_run_id, source_id)
        REFERENCES public.sync_runs (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT source_identity_resolutions_supersedes_fk
        FOREIGN KEY (supersedes_resolution_id, observation_id, source_id)
        REFERENCES public.source_identity_resolutions (id, observation_id, source_id)
        ON DELETE RESTRICT,
    CONSTRAINT source_identity_resolutions_id_assignment_unique
        UNIQUE (id, observation_id, source_record_id, source_id),
    CONSTRAINT source_identity_resolutions_id_source_unique UNIQUE (id, source_id),
    CONSTRAINT source_identity_resolutions_id_observation_unique UNIQUE (id, observation_id, source_id),
    CONSTRAINT source_identity_resolutions_kind_check CHECK (
        resolution_kind IN ('automatic_exact', 'automatic_new', 'human',
                            'human_correction', 'unresolved')
    ),
    CONSTRAINT source_identity_resolutions_actor_check CHECK (length(btrim(actor_label)) > 0),
    CONSTRAINT source_identity_resolutions_evidence_check CHECK (jsonb_typeof(evidence) = 'object'),
    CONSTRAINT source_identity_resolutions_supersedes_check CHECK (
        (resolution_kind = 'unresolved'
            AND source_record_id IS NULL AND supersedes_resolution_id IS NULL)
        OR (resolution_kind IN ('automatic_exact', 'automatic_new')
            AND source_record_id IS NOT NULL AND supersedes_resolution_id IS NULL)
        OR (resolution_kind = 'human'
            AND source_record_id IS NOT NULL)
        OR (resolution_kind = 'human_correction'
            AND source_record_id IS NOT NULL AND supersedes_resolution_id IS NOT NULL)
    )
);

CREATE INDEX source_identity_resolutions_observation_time_idx
    ON public.source_identity_resolutions (observation_id, resolved_at DESC);
CREATE INDEX source_identity_resolutions_record_idx
    ON public.source_identity_resolutions (source_record_id, resolved_at DESC);
CREATE UNIQUE INDEX source_identity_resolutions_one_successor
    ON public.source_identity_resolutions (supersedes_resolution_id)
    WHERE supersedes_resolution_id IS NOT NULL;

CREATE TABLE public.source_observation_identity_current (
    observation_id UUID PRIMARY KEY,
    source_id UUID NOT NULL,
    source_record_id UUID NOT NULL,
    resolution_event_id UUID NOT NULL UNIQUE,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT source_observation_identity_current_event_fk
        FOREIGN KEY (resolution_event_id, observation_id, source_record_id, source_id)
        REFERENCES public.source_identity_resolutions (id, observation_id, source_record_id, source_id)
        ON DELETE RESTRICT,
    CONSTRAINT source_observation_identity_current_observation_fk
        FOREIGN KEY (observation_id, source_id)
        REFERENCES public.source_observations (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT source_observation_identity_current_record_fk
        FOREIGN KEY (source_record_id, source_id)
        REFERENCES public.source_records (id, source_id) ON DELETE RESTRICT
);

CREATE INDEX source_observation_identity_current_record_idx
    ON public.source_observation_identity_current (source_record_id);

CREATE FUNCTION public.guard_current_observation_identity_projection()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $guard_identity_projection$
DECLARE
    resolution public.source_identity_resolutions%ROWTYPE;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'Current identity projection cannot be deleted';
    END IF;
    SELECT * INTO resolution FROM public.source_identity_resolutions
    WHERE id = NEW.resolution_event_id
      AND observation_id = NEW.observation_id
      AND source_id = NEW.source_id
      AND source_record_id = NEW.source_record_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Current identity projection must be backed by its exact resolution event';
    END IF;
    IF TG_OP = 'UPDATE' THEN
        IF resolution.resolution_kind <> 'human_correction'
           OR resolution.supersedes_resolution_id IS DISTINCT FROM OLD.resolution_event_id THEN
            RAISE EXCEPTION 'Current identity projection may change only through an audited human correction';
        END IF;
    END IF;
    RETURN NEW;
END;
$guard_identity_projection$;

CREATE TRIGGER source_observation_identity_current_guard
BEFORE INSERT OR UPDATE OR DELETE ON public.source_observation_identity_current
FOR EACH ROW EXECUTE FUNCTION public.guard_current_observation_identity_projection();

-- A case itself is a review unit. At most one current staged card can represent
-- it; unresolved case cards remain needs_review and have no fabricated identity.
-- `raw_data` remains populated on legacy rows. Modern records/cards obtain the
-- authoritative captured payload through source_observation/version links, so
-- nullable compatibility columns prevent a second mutable raw-payload store.
ALTER TABLE public.source_records ALTER COLUMN raw_data DROP NOT NULL;
ALTER TABLE public.staged_records ALTER COLUMN raw_data DROP NOT NULL;

ALTER TABLE public.source_records
    ADD COLUMN created_from_observation_id UUID,
    ADD COLUMN identity_provenance TEXT NOT NULL DEFAULT 'legacy_pre_migration';

ALTER TABLE public.source_records
    ADD CONSTRAINT source_records_created_observation_fk
        FOREIGN KEY (created_from_observation_id, source_id)
        REFERENCES public.source_observations (id, source_id) ON DELETE RESTRICT,
    ADD CONSTRAINT source_records_identity_provenance_check CHECK (
        (identity_provenance = 'legacy_pre_migration' AND created_from_observation_id IS NULL)
        OR (identity_provenance IN ('automatic_new', 'human_new')
            AND created_from_observation_id IS NOT NULL)
    );

CREATE FUNCTION public.guard_new_source_record_identity()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $guard_new_source_record$
BEGIN
    IF NEW.identity_provenance = 'legacy_pre_migration'
       OR NOT EXISTS (
           SELECT 1 FROM public.source_sync_state s
           WHERE s.source_id = NEW.source_id
             AND s.lock_backend_pid = pg_backend_pid()
             AND EXISTS (
                 SELECT 1 FROM pg_locks l
                 WHERE l.locktype = 'advisory' AND l.pid = pg_backend_pid() AND l.granted
                   AND l.classid = ((s.lock_key >> 32) & 4294967295)::oid
                   AND l.objid = (s.lock_key & 4294967295)::oid AND l.objsubid = 1
             )
       )
       OR NOT EXISTS (
           SELECT 1 FROM public.source_observation_group_members gm
           WHERE gm.observation_id = NEW.created_from_observation_id
             AND gm.member_role = 'current_observation'
       ) THEN
        RAISE EXCEPTION 'New source identities require a current captured observation and source lock';
    END IF;
    RETURN NEW;
END;
$guard_new_source_record$;

CREATE TRIGGER source_records_new_identity_guard
BEFORE INSERT ON public.source_records
FOR EACH ROW EXECUTE FUNCTION public.guard_new_source_record_identity();

-- Extend the prior migration's immutable identity boundary to the explicit
-- provenance added here. Existing legacy identities remain valid and unchanged.
CREATE OR REPLACE FUNCTION public.protect_source_record_identity()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $source_identity$
BEGIN
    IF NEW.source_id IS DISTINCT FROM OLD.source_id
       OR NEW.external_key IS DISTINCT FROM OLD.external_key
       OR NEW.created_from_observation_id IS DISTINCT FROM OLD.created_from_observation_id
       OR NEW.identity_provenance IS DISTINCT FROM OLD.identity_provenance THEN
        RAISE EXCEPTION 'A source record identity and its provenance are immutable';
    END IF;
    RETURN NEW;
END;
$source_identity$;

ALTER TABLE public.staged_records
    ADD COLUMN reconciliation_case_id UUID,
    ADD COLUMN source_observation_id UUID;

ALTER TABLE public.staged_records
    ADD CONSTRAINT staged_records_reconciliation_case_fk
    FOREIGN KEY (reconciliation_case_id, source_id)
    REFERENCES public.source_reconciliation_cases (id, source_id) ON DELETE RESTRICT,
    ADD CONSTRAINT staged_records_case_card_shape_check CHECK (
        reconciliation_case_id IS NULL OR
        (review_status = 'needs_review'
         AND source_record_id IS NULL AND source_record_version_id IS NULL)
    ),
    ADD CONSTRAINT staged_records_observation_card_shape_check CHECK (
        source_observation_id IS NULL OR
        (review_status = 'needs_review'
         AND source_record_id IS NULL AND source_record_version_id IS NULL)
    );

ALTER TABLE public.staged_records
    ADD CONSTRAINT staged_records_observation_fk
    FOREIGN KEY (source_observation_id, source_id)
    REFERENCES public.source_observations (id, source_id) ON DELETE RESTRICT;

CREATE UNIQUE INDEX staged_records_one_current_card_per_case
    ON public.staged_records (reconciliation_case_id)
    WHERE is_current AND reconciliation_case_id IS NOT NULL;
CREATE UNIQUE INDEX staged_records_one_current_card_per_observation
    ON public.staged_records (source_observation_id)
    WHERE is_current AND source_observation_id IS NOT NULL;

CREATE FUNCTION public.assert_open_case_has_one_current_card(p_case_id UUID)
RETURNS VOID
LANGUAGE plpgsql
AS $assert_case_card$
DECLARE
    case_state TEXT;
    current_count BIGINT;
BEGIN
    IF p_case_id IS NULL THEN
        RETURN;
    END IF;
    SELECT state INTO case_state FROM public.source_reconciliation_cases WHERE id = p_case_id;
    IF case_state IS DISTINCT FROM 'open' THEN
        RETURN;
    END IF;
    SELECT count(*) FILTER (WHERE is_current) INTO current_count
    FROM public.staged_records WHERE reconciliation_case_id = p_case_id;
    IF current_count <> 1 THEN
        RAISE EXCEPTION 'Open reconciliation case % must have exactly one current staged card', p_case_id;
    END IF;
END;
$assert_case_card$;

CREATE FUNCTION public.enforce_open_case_current_card()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $enforce_case_card$
BEGIN
    IF TG_TABLE_NAME = 'staged_records' THEN
        IF TG_OP = 'DELETE' THEN
            PERFORM public.assert_open_case_has_one_current_card(OLD.reconciliation_case_id);
        ELSIF TG_OP = 'INSERT' THEN
            PERFORM public.assert_open_case_has_one_current_card(NEW.reconciliation_case_id);
        ELSE
            PERFORM public.assert_open_case_has_one_current_card(NEW.reconciliation_case_id);
            IF NEW.reconciliation_case_id IS DISTINCT FROM OLD.reconciliation_case_id THEN
                PERFORM public.assert_open_case_has_one_current_card(OLD.reconciliation_case_id);
            END IF;
        END IF;
    ELSE
        PERFORM public.assert_open_case_has_one_current_card(NEW.id);
    END IF;
    RETURN NULL;
END;
$enforce_case_card$;

CREATE CONSTRAINT TRIGGER staged_records_open_case_card_deferred
AFTER INSERT OR UPDATE OR DELETE ON public.staged_records
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION public.enforce_open_case_current_card();

CREATE CONSTRAINT TRIGGER source_reconciliation_cases_open_card_deferred
AFTER INSERT OR UPDATE OF state ON public.source_reconciliation_cases
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION public.enforce_open_case_current_card();

CREATE FUNCTION public.protect_staged_reconciliation_case_link()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $protect_case_link$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'Staged record history cannot be deleted';
    END IF;
    IF TG_OP = 'UPDATE'
       AND (NEW.reconciliation_case_id IS DISTINCT FROM OLD.reconciliation_case_id
            OR NEW.source_observation_id IS DISTINCT FROM OLD.source_observation_id) THEN
        RAISE EXCEPTION 'A staged card cannot be reassigned to another case or observation';
    END IF;
    RETURN NEW;
END;
$protect_case_link$;

CREATE TRIGGER staged_records_case_link_immutable
BEFORE INSERT OR UPDATE OR DELETE ON public.staged_records
FOR EACH ROW EXECUTE FUNCTION public.protect_staged_reconciliation_case_link();

-- Versions created by the new workflow must prove both the captured payload
-- and the exact identity-resolution event. Legacy rows retain NULL references.
ALTER TABLE public.source_record_versions
    ADD COLUMN source_observation_id UUID,
    ADD COLUMN identity_resolution_id UUID;

-- Modern versions point to immutable source_observations instead of copying
-- their payload into the legacy raw_values column. Existing legacy payloads are
-- retained byte-for-byte and stay marked with their old fidelity metadata.
ALTER TABLE public.source_record_versions
    ALTER COLUMN raw_values DROP NOT NULL,
    DROP CONSTRAINT source_record_versions_complete_payload_check,
    ADD CONSTRAINT source_record_versions_complete_payload_check CHECK (
        CASE
            WHEN fidelity_status <> 'complete' THEN TRUE
            WHEN value_render_option IS DISTINCT FROM 'FORMATTED_VALUE' THEN FALSE
            WHEN source_observation_id IS NOT NULL THEN
                raw_headers IS NULL AND raw_values IS NULL
            ELSE
                jsonb_typeof(raw_headers) IS NOT DISTINCT FROM 'array'
                AND jsonb_array_length(raw_headers) = 34
                AND jsonb_typeof(raw_values) IS NOT DISTINCT FROM 'array'
                AND jsonb_array_length(raw_values) = 34
        END
    );

ALTER TABLE public.source_record_versions
    ADD CONSTRAINT source_record_versions_observation_fk
        FOREIGN KEY (source_observation_id, source_id, sync_run_id)
        REFERENCES public.source_observations (id, source_id, sync_run_id) ON DELETE RESTRICT,
    ADD CONSTRAINT source_record_versions_identity_resolution_fk
        FOREIGN KEY (identity_resolution_id, source_observation_id, source_record_id, source_id)
        REFERENCES public.source_identity_resolutions (id, observation_id, source_record_id, source_id)
        ON DELETE RESTRICT,
    ADD CONSTRAINT source_record_versions_modern_provenance_pair_check CHECK (
        (source_observation_id IS NULL AND identity_resolution_id IS NULL)
        OR (source_observation_id IS NOT NULL AND identity_resolution_id IS NOT NULL)
    );

-- Authorization is a durable, immutable operator decision. expected_revision
-- may be later than the manifest baseline only if every intervening revision
-- was produced by an applied authorization for this same manifest.
CREATE TABLE public.sync_authorizations (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    source_id UUID NOT NULL,
    sync_run_id UUID NOT NULL,
    manifest_id UUID NOT NULL,
    authorization_kind TEXT NOT NULL,
    snapshot_checksum TEXT NOT NULL,
    manifest_checksum TEXT NOT NULL,
    manifest_baseline_revision BIGINT NOT NULL,
    expected_baseline_revision BIGINT NOT NULL,
    fencing_token BIGINT NOT NULL,
    scope JSONB NOT NULL,
    scope_checksum TEXT NOT NULL,
    actor_label TEXT NOT NULL,
    completeness_evidence JSONB,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT sync_authorizations_run_fk FOREIGN KEY (sync_run_id, source_id)
        REFERENCES public.sync_runs (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT sync_authorizations_manifest_fk FOREIGN KEY (manifest_id, source_id, sync_run_id)
        REFERENCES public.source_reconciliation_manifests (id, source_id, sync_run_id) ON DELETE RESTRICT,
    CONSTRAINT sync_authorizations_manifest_revision_fk FOREIGN KEY (source_id, manifest_baseline_revision)
        REFERENCES public.source_baseline_revisions (source_id, revision) ON DELETE RESTRICT,
    CONSTRAINT sync_authorizations_expected_revision_fk FOREIGN KEY (source_id, expected_baseline_revision)
        REFERENCES public.source_baseline_revisions (source_id, revision) ON DELETE RESTRICT,
    CONSTRAINT sync_authorizations_id_source_unique UNIQUE (id, source_id),
    CONSTRAINT sync_authorizations_kind_check CHECK (authorization_kind IN ('positive', 'negative')),
    CONSTRAINT sync_authorizations_snapshot_checksum_check CHECK (snapshot_checksum ~ '^[0-9a-f]{64}$'),
    CONSTRAINT sync_authorizations_manifest_checksum_check CHECK (manifest_checksum ~ '^[0-9a-f]{64}$'),
    CONSTRAINT sync_authorizations_scope_check CHECK (jsonb_typeof(scope) = 'object'),
    CONSTRAINT sync_authorizations_scope_checksum_check CHECK (scope_checksum ~ '^[0-9a-f]{64}$'),
    CONSTRAINT sync_authorizations_actor_check CHECK (length(btrim(actor_label)) > 0),
    CONSTRAINT sync_authorizations_fencing_check CHECK (fencing_token > 0),
    CONSTRAINT sync_authorizations_revision_order_check CHECK (expected_baseline_revision >= manifest_baseline_revision),
    CONSTRAINT sync_authorizations_negative_evidence_check CHECK (
        authorization_kind <> 'negative' OR
        (completeness_evidence IS NOT NULL AND jsonb_typeof(completeness_evidence) = 'object'
         AND completeness_evidence ? 'operator_attestation'
         AND jsonb_typeof(completeness_evidence->'operator_attestation') = 'string'
         AND length(btrim(completeness_evidence->>'operator_attestation')) > 0)
    ),
    CONSTRAINT sync_authorizations_scope_digest_check CHECK (
        scope_checksum = encode(digest(scope::text, 'sha256'), 'hex')
    )
);

CREATE INDEX sync_authorizations_run_idx
    ON public.sync_authorizations (sync_run_id, created_at);

CREATE TABLE public.sync_authorization_applications (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    authorization_id UUID NOT NULL UNIQUE,
    source_id UUID NOT NULL,
    sync_run_id UUID NOT NULL,
    manifest_id UUID NOT NULL,
    fencing_token BIGINT NOT NULL,
    baseline_revision_before BIGINT NOT NULL,
    baseline_revision_after BIGINT NOT NULL,
    applied_scope JSONB NOT NULL,
    outcome TEXT NOT NULL,
    result JSONB NOT NULL DEFAULT '{}'::jsonb,
    applied_by TEXT NOT NULL,
    applied_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT sync_authorization_applications_authorization_fk
        FOREIGN KEY (authorization_id, source_id)
        REFERENCES public.sync_authorizations (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT sync_authorization_applications_run_fk
        FOREIGN KEY (sync_run_id, source_id)
        REFERENCES public.sync_runs (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT sync_authorization_applications_manifest_fk
        FOREIGN KEY (manifest_id, source_id, sync_run_id)
        REFERENCES public.source_reconciliation_manifests (id, source_id, sync_run_id) ON DELETE RESTRICT,
    CONSTRAINT sync_authorization_applications_before_revision_fk
        FOREIGN KEY (source_id, baseline_revision_before)
        REFERENCES public.source_baseline_revisions (source_id, revision) ON DELETE RESTRICT,
    CONSTRAINT sync_authorization_applications_after_revision_fk
        FOREIGN KEY (source_id, baseline_revision_after)
        REFERENCES public.source_baseline_revisions (source_id, revision)
        DEFERRABLE INITIALLY DEFERRED,
    CONSTRAINT sync_authorization_applications_application_revision_unique
        UNIQUE (id, source_id, baseline_revision_after),
    CONSTRAINT sync_authorization_applications_id_manifest_unique UNIQUE (id, manifest_id),
    CONSTRAINT sync_authorization_applications_fencing_check CHECK (fencing_token > 0),
    CONSTRAINT sync_authorization_applications_revision_step_check CHECK (
        baseline_revision_after IN (baseline_revision_before, baseline_revision_before + 1)
    ),
    CONSTRAINT sync_authorization_applications_scope_check CHECK (jsonb_typeof(applied_scope) = 'object'),
    CONSTRAINT sync_authorization_applications_outcome_check CHECK (outcome IN ('applied', 'applied_no_changes')),
    CONSTRAINT sync_authorization_applications_actor_check CHECK (length(btrim(applied_by)) > 0),
    CONSTRAINT sync_authorization_applications_result_check CHECK (jsonb_typeof(result) = 'object')
);

-- Normalize the explicit authorization scope as well as retaining its exact
-- JSON/checksum preview. Application items make retries and overlapping scopes
-- detectable without treating a whole manifest as an implicit authorization.
CREATE TABLE public.sync_authorization_scope_items (
    authorization_id UUID NOT NULL,
    source_id UUID NOT NULL,
    item_kind TEXT NOT NULL,
    item_id UUID NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (authorization_id, item_kind, item_id),
    UNIQUE (authorization_id, source_id, item_kind, item_id),
    CONSTRAINT sync_authorization_scope_items_auth_fk
        FOREIGN KEY (authorization_id, source_id)
        REFERENCES public.sync_authorizations (id, source_id) ON DELETE RESTRICT,
    CONSTRAINT sync_authorization_scope_items_kind_check
        CHECK (item_kind IN ('observation', 'group', 'source_record', 'case'))
);

CREATE TABLE public.sync_authorization_application_items (
    application_id UUID NOT NULL,
    authorization_id UUID NOT NULL,
    source_id UUID NOT NULL,
    manifest_id UUID NOT NULL,
    item_kind TEXT NOT NULL,
    item_id UUID NOT NULL,
    applied_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (application_id, item_kind, item_id),
    UNIQUE (manifest_id, item_kind, item_id),
    CONSTRAINT sync_authorization_application_items_app_fk
        FOREIGN KEY (application_id, manifest_id)
        REFERENCES public.sync_authorization_applications (id, manifest_id) ON DELETE RESTRICT,
    CONSTRAINT sync_authorization_application_items_scope_fk
        FOREIGN KEY (authorization_id, source_id, item_kind, item_id)
        REFERENCES public.sync_authorization_scope_items (authorization_id, source_id, item_kind, item_id)
        ON DELETE RESTRICT,
    CONSTRAINT sync_authorization_application_items_kind_check
        CHECK (item_kind IN ('observation', 'group', 'source_record', 'case'))
);

CREATE INDEX sync_authorization_scope_items_source_idx
    ON public.sync_authorization_scope_items (source_id, item_kind, item_id);
CREATE INDEX sync_authorization_application_items_auth_idx
    ON public.sync_authorization_application_items (authorization_id, applied_at);

ALTER TABLE public.source_baseline_revisions
    ADD CONSTRAINT source_baseline_manifest_fk
        FOREIGN KEY (manifest_id, source_id)
        REFERENCES public.source_reconciliation_manifests (id, source_id) ON DELETE RESTRICT,
    ADD CONSTRAINT source_baseline_authorization_fk
        FOREIGN KEY (authorization_id, source_id)
        REFERENCES public.sync_authorizations (id, source_id) ON DELETE RESTRICT,
    ADD CONSTRAINT source_baseline_application_fk
        FOREIGN KEY (application_id, source_id, revision)
        REFERENCES public.sync_authorization_applications (id, source_id, baseline_revision_after)
        DEFERRABLE INITIALLY DEFERRED,
    ADD CONSTRAINT source_baseline_resolution_fk
        FOREIGN KEY (identity_resolution_id, source_id)
        REFERENCES public.source_identity_resolutions (id, source_id) ON DELETE RESTRICT;

ALTER TABLE public.sync_authorization_applications
    ADD CONSTRAINT sync_authorization_applications_auth_matches_check
    CHECK (baseline_revision_after >= baseline_revision_before);

CREATE INDEX sync_authorization_applications_manifest_idx
    ON public.sync_authorization_applications (manifest_id, applied_at);

-- Add resolution/run pair uniqueness and resolve source-record version links.
ALTER TABLE public.source_identity_resolutions
    ADD CONSTRAINT source_identity_resolutions_id_source_run_record_obs_unique
    UNIQUE (id, source_id, captured_sync_run_id, source_record_id, observation_id);

ALTER TABLE public.source_record_versions
    ADD CONSTRAINT source_record_versions_identity_capture_fk
    FOREIGN KEY (identity_resolution_id, source_id, sync_run_id, source_record_id, source_observation_id)
    REFERENCES public.source_identity_resolutions
        (id, source_id, captured_sync_run_id, source_record_id, observation_id)
    ON DELETE RESTRICT;

-- Constraint triggers validate group cardinality at transaction end. MISSING
-- must have prior identities only; safe one-to-one results have exactly one
-- current observation and one prior identity. AMBIGUOUS retains candidates.
CREATE FUNCTION public.assert_source_observation_group_shape()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $assert_group_shape$
DECLARE
    target_group UUID;
    group_kind TEXT;
    observation_count INTEGER;
    prior_count INTEGER;
    candidate_count INTEGER;
    previous_observation_count INTEGER;
    candidate_observation_count INTEGER;
BEGIN
    IF TG_OP = 'DELETE' THEN
        target_group := OLD.group_id;
    ELSIF TG_TABLE_NAME = 'source_observation_groups' THEN
        target_group := NEW.id;
    ELSE
        target_group := NEW.group_id;
    END IF;
    SELECT result_kind INTO group_kind
    FROM public.source_observation_groups WHERE id = target_group;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;

    SELECT count(*) FILTER (WHERE member_role = 'current_observation'),
           count(*) FILTER (WHERE member_role = 'previous_identity'),
           count(*) FILTER (WHERE member_role = 'candidate_identity'),
           count(*) FILTER (WHERE member_role = 'previous_observation'),
           count(*) FILTER (WHERE member_role = 'candidate_observation')
    INTO observation_count, prior_count, candidate_count,
         previous_observation_count, candidate_observation_count
    FROM public.source_observation_group_members
    WHERE group_id = target_group;

    IF group_kind = 'missing' AND (observation_count <> 0 OR prior_count < 1 OR candidate_count <> 0
                                   OR previous_observation_count <> 0 OR candidate_observation_count <> 0) THEN
        RAISE EXCEPTION 'MISSING groups require prior identities and no current observations or candidates';
    ELSIF group_kind IN ('unchanged', 'reappeared')
          AND (observation_count <> 1 OR prior_count <> 1 OR candidate_count <> 0
               OR previous_observation_count <> 0 OR candidate_observation_count <> 0) THEN
        RAISE EXCEPTION '% groups require one exact current observation and one prior identity', group_kind;
    ELSIF group_kind = 'new'
          AND (observation_count <> 1 OR prior_count <> 0 OR candidate_count <> 0
               OR previous_observation_count <> 0 OR candidate_observation_count <> 0) THEN
        RAISE EXCEPTION 'NEW groups require exactly one current observation and no prior identity';
    ELSIF group_kind = 'modified_candidate'
          AND (observation_count < 1 OR prior_count <> 0
               OR candidate_count + candidate_observation_count < 1
               OR previous_observation_count <> 0) THEN
        RAISE EXCEPTION 'MODIFIED_CANDIDATE groups require current observations and candidate identities';
    ELSIF group_kind = 'ambiguous'
          AND (observation_count + previous_observation_count + candidate_observation_count
               + prior_count + candidate_count < 1) THEN
        RAISE EXCEPTION 'AMBIGUOUS groups must retain at least one observation or identity candidate';
    END IF;
    RETURN NULL;
END;
$assert_group_shape$;

CREATE CONSTRAINT TRIGGER source_observation_group_shape_deferred
AFTER INSERT OR UPDATE ON public.source_observation_groups
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION public.assert_source_observation_group_shape();

CREATE CONSTRAINT TRIGGER source_observation_group_members_shape_deferred
AFTER INSERT OR UPDATE OR DELETE ON public.source_observation_group_members
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION public.assert_source_observation_group_shape();

-- Validate run/manifest coupling, snapshot checksum, baseline and phase. The
-- immutable manifest is the authoritative reconciliation record; sync_runs
-- fields are its operational projection.
CREATE FUNCTION public.validate_source_reconciliation_manifest()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $validate_manifest$
DECLARE
    run_row public.sync_runs%ROWTYPE;
BEGIN
    SELECT * INTO run_row FROM public.sync_runs
    WHERE id = NEW.sync_run_id AND source_id = NEW.source_id
    FOR UPDATE;
    IF run_row.id IS NULL OR run_row.capture_state IS DISTINCT FROM 'captured'
       OR run_row.reconciliation_state NOT IN ('pending', 'reconciled')
       OR run_row.snapshot_checksum IS DISTINCT FROM NEW.snapshot_checksum
       OR run_row.baseline_revision IS DISTINCT FROM NEW.baseline_revision THEN
        RAISE EXCEPTION 'Manifest must match a captured run, its snapshot checksum and its frozen baseline revision';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM public.source_sync_state s
        WHERE s.source_id = NEW.source_id
          AND s.current_baseline_revision = NEW.baseline_revision
          AND s.lock_backend_pid = pg_backend_pid()
          AND EXISTS (
              SELECT 1 FROM pg_locks l
              WHERE l.locktype = 'advisory' AND l.pid = pg_backend_pid() AND l.granted
                AND l.classid = ((s.lock_key >> 32) & 4294967295)::oid
                AND l.objid = (s.lock_key & 4294967295)::oid AND l.objsubid = 1
          )
    ) THEN
        RAISE EXCEPTION 'Manifest creation requires the source lock and current baseline revision';
    END IF;
    RETURN NEW;
END;
$validate_manifest$;

CREATE TRIGGER source_reconciliation_manifest_validate
BEFORE INSERT ON public.source_reconciliation_manifests
FOR EACH ROW EXECUTE FUNCTION public.validate_source_reconciliation_manifest();

-- Identity resolutions retain capture provenance separately from later human
-- resolution time/run. Automatic associations are accepted only for exact,
-- non-ambiguous result groups; ambiguous/modified results require human events.
CREATE FUNCTION public.validate_source_identity_resolution()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $validate_resolution$
DECLARE
    capture_group_kind TEXT;
    member_match BOOLEAN;
    prior_resolution UUID;
    record_provenance TEXT;
    record_created_observation UUID;
BEGIN
    SELECT g.result_kind INTO capture_group_kind
    FROM public.source_observation_groups g
    JOIN public.source_observation_group_members m ON m.group_id = g.id
    WHERE m.observation_id = NEW.observation_id
      AND m.member_role = 'current_observation'
    ORDER BY g.created_at DESC
    LIMIT 1;

    IF NEW.resolution_kind = 'automatic_exact' THEN
        IF capture_group_kind IS NULL OR capture_group_kind NOT IN ('unchanged', 'reappeared') THEN
            RAISE EXCEPTION 'Automatic exact identity requires an unchanged or reappeared exact group';
        END IF;
        SELECT EXISTS (
            SELECT 1 FROM public.source_observation_group_members m
            JOIN public.source_observation_groups g ON g.id = m.group_id
            WHERE m.observation_id = NEW.observation_id
              AND m.source_record_id = NEW.source_record_id
              AND m.member_role = 'previous_identity'
              AND g.result_kind = capture_group_kind
        ) INTO member_match;
        IF NOT member_match THEN
            RAISE EXCEPTION 'Automatic exact identity must match the prior identity in the immutable group';
        END IF;
    ELSIF NEW.resolution_kind = 'automatic_new' THEN
        IF capture_group_kind IS DISTINCT FROM 'new' THEN
            RAISE EXCEPTION 'Automatic new identity requires a unique NEW group';
        END IF;
    END IF;

    SELECT identity_provenance, created_from_observation_id
    INTO record_provenance, record_created_observation
    FROM public.source_records
    WHERE id = NEW.source_record_id AND source_id = NEW.source_id;
    IF NEW.resolution_kind = 'automatic_new'
       AND record_provenance IS DISTINCT FROM 'automatic_new' THEN
        RAISE EXCEPTION 'Automatic new resolution requires an automatically created source identity';
    END IF;
    IF NEW.resolution_kind = 'human'
       AND record_provenance = 'human_new'
       AND record_created_observation IS DISTINCT FROM NEW.observation_id THEN
        RAISE EXCEPTION 'Human-created source identity must retain its originating observation';
    END IF;

    SELECT resolution_event_id INTO prior_resolution
    FROM public.source_observation_identity_current
    WHERE observation_id = NEW.observation_id;
    IF NEW.resolution_kind = 'human_correction'
       AND NEW.supersedes_resolution_id IS DISTINCT FROM prior_resolution THEN
        RAISE EXCEPTION 'Human correction must supersede the currently effective resolution';
    ELSIF NEW.resolution_kind <> 'human_correction' AND prior_resolution IS NOT NULL THEN
        RAISE EXCEPTION 'An observation already has a current identity; corrections must append a superseding human event';
    END IF;
    RETURN NEW;
END;
$validate_resolution$;

CREATE TRIGGER source_identity_resolution_validate
BEFORE INSERT ON public.source_identity_resolutions
FOR EACH ROW EXECUTE FUNCTION public.validate_source_identity_resolution();

CREATE FUNCTION public.project_current_source_identity_resolution()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $project_resolution$
BEGIN
    INSERT INTO public.source_observation_identity_current (
        observation_id, source_id, source_record_id, resolution_event_id, updated_at
    ) VALUES (
        NEW.observation_id, NEW.source_id, NEW.source_record_id, NEW.id, now()
    )
    ON CONFLICT (observation_id) DO UPDATE
       SET source_id = EXCLUDED.source_id,
           source_record_id = EXCLUDED.source_record_id,
           resolution_event_id = EXCLUDED.resolution_event_id,
           updated_at = EXCLUDED.updated_at;
    RETURN NULL;
END;
$project_resolution$;

CREATE TRIGGER source_identity_resolution_project_current
AFTER INSERT ON public.source_identity_resolutions
FOR EACH ROW EXECUTE FUNCTION public.project_current_source_identity_resolution();

CREATE FUNCTION public.advance_baseline_for_human_resolution()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $human_resolution_revision$
DECLARE
    state_row public.source_sync_state%ROWTYPE;
    next_revision BIGINT;
BEGIN
    IF NEW.resolution_kind NOT IN ('human', 'human_correction') THEN
        RETURN NULL;
    END IF;
    SELECT * INTO state_row FROM public.source_sync_state
    WHERE source_id = NEW.source_id FOR UPDATE;
    IF NOT FOUND OR state_row.lock_backend_pid IS DISTINCT FROM pg_backend_pid() THEN
        RAISE EXCEPTION 'Human identity resolution requires the source advisory lock';
    END IF;
    next_revision := state_row.current_baseline_revision + 1;
    INSERT INTO public.source_baseline_revisions (
        source_id, revision, parent_revision, revision_kind,
        identity_resolution_id, actor_label, fencing_token, details
    ) VALUES (
        NEW.source_id, next_revision, state_row.current_baseline_revision,
        'human_resolution', NEW.id, NEW.actor_label, state_row.fencing_token,
        jsonb_build_object('observation_id', NEW.observation_id,
                           'source_record_id', NEW.source_record_id,
                           'resolution_kind', NEW.resolution_kind)
    );
    UPDATE public.source_sync_state
    SET current_baseline_revision = next_revision, updated_at = now()
    WHERE source_id = NEW.source_id;
    RETURN NULL;
END;
$human_resolution_revision$;

CREATE TRIGGER source_identity_resolution_advance_baseline
AFTER INSERT ON public.source_identity_resolutions
FOR EACH ROW EXECUTE FUNCTION public.advance_baseline_for_human_resolution();

-- Preserve case history separately from the current case projection.
CREATE FUNCTION public.record_reconciliation_case_event()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $case_event$
DECLARE
    kind TEXT;
    run_id UUID;
    previous_state TEXT;
BEGIN
    IF TG_OP = 'INSERT' THEN
        kind := 'case_opened';
        run_id := NEW.opened_run_id;
        previous_state := NULL;
    ELSIF OLD.state IS DISTINCT FROM NEW.state THEN
        kind := CASE NEW.state WHEN 'resolved' THEN 'case_resolved' ELSE 'case_closed' END;
        run_id := NEW.closed_run_id;
        previous_state := OLD.state;
    ELSIF OLD.last_seen_run_id IS DISTINCT FROM NEW.last_seen_run_id THEN
        kind := 'case_observed';
        run_id := NEW.last_seen_run_id;
        previous_state := OLD.state;
    ELSE
        RETURN NULL;
    END IF;
    INSERT INTO public.source_reconciliation_case_events (
        source_id, case_id, sync_run_id, event_type, actor_label, evidence
    ) VALUES (
        NEW.source_id, NEW.id, run_id, kind, session_user,
        jsonb_build_object('state_before', previous_state,
                           'state_after', NEW.state,
                           'case_fingerprint', NEW.case_fingerprint)
    );
    RETURN NULL;
END;
$case_event$;

CREATE TRIGGER source_reconciliation_cases_audit
AFTER INSERT OR UPDATE ON public.source_reconciliation_cases
FOR EACH ROW EXECUTE FUNCTION public.record_reconciliation_case_event();

-- Append-only rows. Current case state and identity projection are explicit
-- projections; the event/history relations cannot be rewritten or deleted.
CREATE FUNCTION public.reject_new_staging_history_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $reject_new_history$
BEGIN
    RAISE EXCEPTION 'Capture, reconciliation and authorization history is immutable';
END;
$reject_new_history$;

CREATE TRIGGER source_observations_immutable
BEFORE UPDATE OR DELETE ON public.source_observations
FOR EACH ROW EXECUTE FUNCTION public.reject_new_staging_history_mutation();
CREATE TRIGGER source_reconciliation_manifests_immutable
BEFORE UPDATE OR DELETE ON public.source_reconciliation_manifests
FOR EACH ROW EXECUTE FUNCTION public.reject_new_staging_history_mutation();
CREATE TRIGGER source_observation_groups_immutable
BEFORE UPDATE OR DELETE ON public.source_observation_groups
FOR EACH ROW EXECUTE FUNCTION public.reject_new_staging_history_mutation();
CREATE TRIGGER source_observation_group_members_immutable
BEFORE UPDATE OR DELETE ON public.source_observation_group_members
FOR EACH ROW EXECUTE FUNCTION public.reject_new_staging_history_mutation();
CREATE TRIGGER source_identity_resolutions_immutable
BEFORE UPDATE OR DELETE ON public.source_identity_resolutions
FOR EACH ROW EXECUTE FUNCTION public.reject_new_staging_history_mutation();
CREATE TRIGGER source_reconciliation_case_events_immutable
BEFORE UPDATE OR DELETE ON public.source_reconciliation_case_events
FOR EACH ROW EXECUTE FUNCTION public.reject_new_staging_history_mutation();
CREATE TRIGGER sync_authorizations_immutable
BEFORE UPDATE OR DELETE ON public.sync_authorizations
FOR EACH ROW EXECUTE FUNCTION public.reject_new_staging_history_mutation();
CREATE TRIGGER sync_authorization_applications_immutable
BEFORE UPDATE OR DELETE ON public.sync_authorization_applications
FOR EACH ROW EXECUTE FUNCTION public.reject_new_staging_history_mutation();
CREATE TRIGGER source_baseline_revisions_immutable
BEFORE UPDATE OR DELETE ON public.source_baseline_revisions
FOR EACH ROW EXECUTE FUNCTION public.reject_new_staging_history_mutation();

CREATE FUNCTION public.protect_source_sync_state()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $protect_sync_state$
BEGIN
    IF NEW.source_id IS DISTINCT FROM OLD.source_id OR NEW.lock_key IS DISTINCT FROM OLD.lock_key THEN
        RAISE EXCEPTION 'Source sync state identity and lock key are immutable';
    END IF;
    IF NEW.fencing_token < OLD.fencing_token OR NEW.fencing_token > OLD.fencing_token + 1 THEN
        RAISE EXCEPTION 'Fencing token must remain stable or advance exactly once';
    END IF;
    IF NEW.current_baseline_revision < OLD.current_baseline_revision
       OR NEW.current_baseline_revision > OLD.current_baseline_revision + 1 THEN
        RAISE EXCEPTION 'Baseline revision must remain stable or advance exactly once';
    END IF;
    IF (NEW.fencing_token IS DISTINCT FROM OLD.fencing_token
        OR NEW.current_baseline_revision IS DISTINCT FROM OLD.current_baseline_revision)
       AND NOT EXISTS (
           SELECT 1 FROM pg_locks l
           WHERE l.locktype = 'advisory'
             AND l.pid = pg_backend_pid()
             AND l.granted
             AND l.classid = ((OLD.lock_key >> 32) & 4294967295)::oid
             AND l.objid = (OLD.lock_key & 4294967295)::oid
             AND l.objsubid = 1
       ) THEN
        RAISE EXCEPTION 'Fencing and baseline revisions require the held source advisory lock';
    END IF;
    RETURN NEW;
END;
$protect_sync_state$;

CREATE TRIGGER source_sync_state_guard
BEFORE UPDATE ON public.source_sync_state
FOR EACH ROW EXECUTE FUNCTION public.protect_source_sync_state();

-- Session-level lock acquisition helper. It records a fencing token only after
-- the advisory lock succeeds. The function is deliberately not granted to an
-- operator role in this migration; permissions remain a separately reviewed
-- deployment decision.
CREATE FUNCTION public.acquire_source_sync_lock(p_source_id UUID)
RETURNS TABLE (acquired BOOLEAN, fencing_token BIGINT, lock_key BIGINT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $acquire_source_lock$
DECLARE
    state_row public.source_sync_state%ROWTYPE;
    got_lock BOOLEAN;
    already_held BOOLEAN;
BEGIN
    SELECT * INTO state_row FROM public.source_sync_state
    WHERE source_id = p_source_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'No sync state is registered for source %', p_source_id;
    END IF;

    SELECT EXISTS (
        SELECT 1 FROM pg_locks l
        WHERE l.locktype = 'advisory' AND l.pid = pg_backend_pid() AND l.granted
          AND l.classid = ((state_row.lock_key >> 32) & 4294967295)::oid
          AND l.objid = (state_row.lock_key & 4294967295)::oid
          AND l.objsubid = 1
    ) INTO already_held;
    IF already_held THEN
        RAISE EXCEPTION 'This PostgreSQL session already holds the source advisory lock';
    END IF;
    got_lock := pg_try_advisory_lock(state_row.lock_key);
    IF NOT got_lock THEN
        RETURN QUERY SELECT FALSE, state_row.fencing_token, state_row.lock_key;
        RETURN;
    END IF;

    BEGIN
        UPDATE public.source_sync_state
        SET fencing_token = fencing_token + 1,
            lock_backend_pid = pg_backend_pid(),
            updated_at = now()
        WHERE source_id = p_source_id
        RETURNING * INTO state_row;
    EXCEPTION WHEN OTHERS THEN
        PERFORM pg_advisory_unlock(state_row.lock_key);
        RAISE;
    END;

    RETURN QUERY SELECT TRUE, state_row.fencing_token, state_row.lock_key;
END;
$acquire_source_lock$;

CREATE FUNCTION public.release_source_sync_lock(p_source_id UUID, p_fencing_token BIGINT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $release_source_lock$
DECLARE
    state_row public.source_sync_state%ROWTYPE;
    released BOOLEAN;
BEGIN
    SELECT * INTO state_row FROM public.source_sync_state
    WHERE source_id = p_source_id FOR UPDATE;
    IF NOT FOUND OR state_row.lock_backend_pid <> pg_backend_pid()
       OR state_row.fencing_token <> p_fencing_token THEN
        RAISE EXCEPTION 'Lock release requires the owning PostgreSQL session and current fencing token';
    END IF;
    UPDATE public.source_sync_state
    SET lock_backend_pid = NULL, updated_at = now()
    WHERE source_id = p_source_id;
    released := pg_advisory_unlock(state_row.lock_key);
    IF NOT released THEN
        RAISE EXCEPTION 'PostgreSQL advisory lock was not held by this session';
    END IF;
    RETURN released;
END;
$release_source_lock$;

CREATE FUNCTION public.validate_sync_authorization()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $validate_authorization$
DECLARE
    manifest_row public.source_reconciliation_manifests%ROWTYPE;
    current_revision BIGINT;
    current_fence BIGINT;
    bad_revision BOOLEAN;
BEGIN
    SELECT * INTO manifest_row FROM public.source_reconciliation_manifests
    WHERE id = NEW.manifest_id AND source_id = NEW.source_id AND sync_run_id = NEW.sync_run_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Authorization manifest does not match its source and run';
    END IF;
    SELECT current_baseline_revision, fencing_token
    INTO current_revision, current_fence
    FROM public.source_sync_state
    WHERE source_id = NEW.source_id
    FOR UPDATE;
    IF current_revision IS DISTINCT FROM NEW.expected_baseline_revision
       OR current_fence IS DISTINCT FROM NEW.fencing_token
       OR NOT EXISTS (
           SELECT 1 FROM public.source_sync_state s
           WHERE s.source_id = NEW.source_id
             AND s.lock_backend_pid = pg_backend_pid()
             AND EXISTS (
                 SELECT 1 FROM pg_locks l
                 WHERE l.locktype = 'advisory' AND l.pid = pg_backend_pid() AND l.granted
                   AND l.classid = ((s.lock_key >> 32) & 4294967295)::oid
                   AND l.objid = (s.lock_key & 4294967295)::oid AND l.objsubid = 1
             )
       ) THEN
        RAISE EXCEPTION 'Authorization baseline or fencing token is stale';
    END IF;
    IF NEW.manifest_baseline_revision IS DISTINCT FROM manifest_row.baseline_revision THEN
        RAISE EXCEPTION 'Authorization cannot change the baseline revision captured by its manifest';
    END IF;
    IF NEW.expected_baseline_revision < manifest_row.baseline_revision_after_reconciliation THEN
        RAISE EXCEPTION 'Authorization baseline must include the manifest reconciliation revision';
    END IF;
    IF NEW.snapshot_checksum IS DISTINCT FROM manifest_row.snapshot_checksum
       OR NEW.manifest_checksum IS DISTINCT FROM manifest_row.manifest_checksum THEN
        RAISE EXCEPTION 'Authorization checksums must exactly match the immutable manifest';
    END IF;
    SELECT EXISTS (
        SELECT 1 FROM public.source_baseline_revisions r
        WHERE r.source_id = NEW.source_id
          AND r.revision > NEW.manifest_baseline_revision
          AND r.revision <= NEW.expected_baseline_revision
          AND r.manifest_id IS DISTINCT FROM NEW.manifest_id
    ) INTO bad_revision;
    IF bad_revision THEN
        RAISE EXCEPTION 'Manifest is stale: an intervening baseline revision was not produced by this manifest';
    END IF;
    RETURN NEW;
END;
$validate_authorization$;

CREATE TRIGGER sync_authorizations_validate
BEFORE INSERT ON public.sync_authorizations
FOR EACH ROW EXECUTE FUNCTION public.validate_sync_authorization();

CREATE FUNCTION public.validate_sync_authorization_application()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $validate_application$
DECLARE
    auth public.sync_authorizations%ROWTYPE;
    sync_state public.source_sync_state%ROWTYPE;
    manifest_base BIGINT;
BEGIN
    SELECT * INTO auth FROM public.sync_authorizations
    WHERE id = NEW.authorization_id AND source_id = NEW.source_id
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Application must reference a persisted authorization';
    END IF;
    SELECT * INTO sync_state FROM public.source_sync_state
    WHERE source_id = NEW.source_id FOR UPDATE;
    SELECT baseline_revision INTO manifest_base FROM public.source_reconciliation_manifests
    WHERE id = NEW.manifest_id AND source_id = NEW.source_id AND sync_run_id = NEW.sync_run_id;

    IF NEW.sync_run_id IS DISTINCT FROM auth.sync_run_id
       OR NEW.manifest_id IS DISTINCT FROM auth.manifest_id
       OR NEW.baseline_revision_before < auth.expected_baseline_revision
       OR sync_state.current_baseline_revision IS DISTINCT FROM NEW.baseline_revision_before
       OR sync_state.fencing_token IS DISTINCT FROM NEW.fencing_token
       OR sync_state.lock_backend_pid IS DISTINCT FROM pg_backend_pid()
       OR NOT EXISTS (
           SELECT 1 FROM pg_locks l
           WHERE l.locktype = 'advisory' AND l.pid = pg_backend_pid() AND l.granted
             AND l.classid = ((sync_state.lock_key >> 32) & 4294967295)::oid
             AND l.objid = (sync_state.lock_key & 4294967295)::oid AND l.objsubid = 1
       )
       OR manifest_base IS DISTINCT FROM auth.manifest_baseline_revision THEN
        RAISE EXCEPTION 'Application no longer matches its authorization, manifest, baseline or fencing token';
    END IF;
    IF EXISTS (
        SELECT 1 FROM public.source_baseline_revisions r
        WHERE r.source_id = NEW.source_id
          AND r.revision > auth.expected_baseline_revision
          AND r.revision <= NEW.baseline_revision_before
          AND (r.manifest_id IS DISTINCT FROM NEW.manifest_id
               OR r.revision_kind NOT IN ('sync_application'))
    ) THEN
        RAISE EXCEPTION 'Authorization is stale: baseline advanced outside prior applications of this manifest';
    END IF;
    RETURN NEW;
END;
$validate_application$;

CREATE TRIGGER sync_authorization_applications_validate
BEFORE INSERT ON public.sync_authorization_applications
FOR EACH ROW EXECUTE FUNCTION public.validate_sync_authorization_application();

CREATE FUNCTION public.assert_sync_authorization_application_at_commit()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $assert_application$
DECLARE
    current_revision BIGINT;
BEGIN
    SELECT current_baseline_revision INTO current_revision
    FROM public.source_sync_state WHERE source_id = NEW.source_id;
    IF NEW.baseline_revision_after = NEW.baseline_revision_before + 1 THEN
        IF NOT EXISTS (
            SELECT 1 FROM public.source_baseline_revisions r
            WHERE r.source_id = NEW.source_id
              AND r.revision = NEW.baseline_revision_after
              AND r.parent_revision = NEW.baseline_revision_before
              AND r.manifest_id = NEW.manifest_id
              AND r.authorization_id = NEW.authorization_id
              AND r.application_id = NEW.id
              AND r.fencing_token = NEW.fencing_token
        ) OR current_revision IS DISTINCT FROM NEW.baseline_revision_after THEN
            RAISE EXCEPTION 'Revision-advancing application must atomically create and activate its matching baseline revision';
        END IF;
    ELSIF current_revision IS DISTINCT FROM NEW.baseline_revision_before THEN
        RAISE EXCEPTION 'No-change application cannot leave a different current baseline revision';
    END IF;
    RETURN NULL;
END;
$assert_application$;

CREATE CONSTRAINT TRIGGER sync_authorization_application_complete_deferred
AFTER INSERT ON public.sync_authorization_applications
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION public.assert_sync_authorization_application_at_commit();

CREATE FUNCTION public.validate_sync_authorization_scope_item()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $validate_scope_item$
DECLARE
    auth public.sync_authorizations%ROWTYPE;
    group_manifest UUID;
    group_kind TEXT;
    case_source UUID;
BEGIN
    SELECT * INTO auth FROM public.sync_authorizations
    WHERE id = NEW.authorization_id AND source_id = NEW.source_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Scope item requires a persisted authorization';
    END IF;

    IF NEW.item_kind = 'observation' THEN
        IF auth.authorization_kind <> 'positive' OR NOT EXISTS (
            SELECT 1 FROM public.source_observations o
            WHERE o.id = NEW.item_id AND o.source_id = NEW.source_id
              AND o.sync_run_id = auth.sync_run_id
        ) THEN
            RAISE EXCEPTION 'Positive observation scope item must belong to the authorized capture';
        END IF;
    ELSIF NEW.item_kind = 'group' THEN
        SELECT manifest_id, result_kind INTO group_manifest, group_kind
        FROM public.source_observation_groups
        WHERE id = NEW.item_id AND source_id = NEW.source_id
          AND sync_run_id = auth.sync_run_id;
        IF NOT FOUND OR group_manifest <> auth.manifest_id THEN
            RAISE EXCEPTION 'Group scope item must belong to the authorized manifest';
        END IF;
        IF auth.authorization_kind = 'negative'
           AND group_kind NOT IN ('missing', 'modified_candidate', 'ambiguous') THEN
            RAISE EXCEPTION 'Negative scope may include only missing, modified or explicitly reviewed ambiguous groups';
        END IF;
    ELSIF NEW.item_kind = 'source_record' THEN
        IF auth.authorization_kind <> 'negative'
           OR NOT EXISTS (
               SELECT 1 FROM public.source_records sr
               JOIN public.source_observation_group_members gm
                 ON gm.source_record_id = sr.id AND gm.source_id = sr.source_id
               JOIN public.source_observation_groups g ON g.id = gm.group_id
               WHERE sr.id = NEW.item_id AND sr.source_id = NEW.source_id
                 AND g.manifest_id = auth.manifest_id
                 AND g.result_kind IN ('missing', 'modified_candidate', 'ambiguous')
           ) THEN
            RAISE EXCEPTION 'Negative source-record scope must be a candidate in this manifest';
        END IF;
    ELSIF NEW.item_kind = 'case' THEN
        SELECT source_id INTO case_source FROM public.source_reconciliation_cases
        WHERE id = NEW.item_id;
        IF case_source IS DISTINCT FROM NEW.source_id
           OR NOT EXISTS (
               SELECT 1 FROM public.source_observation_groups g
               WHERE g.case_id = NEW.item_id AND g.manifest_id = auth.manifest_id
           ) THEN
            RAISE EXCEPTION 'Case scope item must be present in the authorized manifest';
        END IF;
    END IF;
    RETURN NEW;
END;
$validate_scope_item$;

CREATE TRIGGER sync_authorization_scope_items_validate
BEFORE INSERT ON public.sync_authorization_scope_items
FOR EACH ROW EXECUTE FUNCTION public.validate_sync_authorization_scope_item();

-- The immutable JSON scope and its normalized rows are two projections of the
-- same decision.  `items` is required even for an empty scope, where it must
-- be the empty array.  This deferred assertion permits the authorization and
-- its rows to be inserted in one transaction in either statement order that
-- their foreign keys allow, while preventing either projection from committing
-- on its own.
CREATE FUNCTION public.assert_sync_authorization_scope_items_at_commit()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $assert_authorization_scope_items$
DECLARE
    checked_authorization_id UUID;
    checked_source_id UUID;
    json_items JSONB;
    json_item JSONB;
BEGIN
    IF TG_TABLE_NAME = 'sync_authorizations' THEN
        checked_authorization_id := NEW.id;
        checked_source_id := NEW.source_id;
    ELSE
        checked_authorization_id := NEW.authorization_id;
        checked_source_id := NEW.source_id;
    END IF;

    SELECT a.scope->'items' INTO json_items
    FROM public.sync_authorizations a
    WHERE a.id = checked_authorization_id AND a.source_id = checked_source_id;

    IF jsonb_typeof(json_items) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'Authorization scope.items must be an array (use [] for an empty scope)';
    END IF;

    FOR json_item IN SELECT value FROM jsonb_array_elements(json_items)
    LOOP
        IF jsonb_typeof(json_item) <> 'object'
           OR jsonb_typeof(json_item->'item_kind') <> 'string'
           OR jsonb_typeof(json_item->'item_id') <> 'string'
           OR json_item->>'item_kind' NOT IN ('observation', 'group', 'source_record', 'case')
           OR json_item->>'item_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
           OR json_item <> jsonb_build_object(
               'item_kind', json_item->>'item_kind',
               'item_id', json_item->>'item_id'
           ) THEN
            RAISE EXCEPTION 'Authorization scope.items entries must be {item_kind, item_id} UUID pairs';
        END IF;
    END LOOP;

    IF EXISTS (
        SELECT 1
        FROM jsonb_array_elements(json_items) AS entry(value)
        GROUP BY entry.value->>'item_kind', (entry.value->>'item_id')::uuid
        HAVING count(*) > 1
    ) THEN
        RAISE EXCEPTION 'Authorization scope.items cannot contain duplicate item_kind/item_id pairs';
    END IF;

    IF EXISTS (
        (
            SELECT entry.value->>'item_kind' AS item_kind,
                   (entry.value->>'item_id')::uuid AS item_id
            FROM jsonb_array_elements(json_items) AS entry(value)
            EXCEPT
            SELECT si.item_kind, si.item_id
            FROM public.sync_authorization_scope_items si
            WHERE si.authorization_id = checked_authorization_id
              AND si.source_id = checked_source_id
        )
        UNION ALL
        (
            SELECT si.item_kind, si.item_id
            FROM public.sync_authorization_scope_items si
            WHERE si.authorization_id = checked_authorization_id
              AND si.source_id = checked_source_id
            EXCEPT
            SELECT entry.value->>'item_kind',
                   (entry.value->>'item_id')::uuid
            FROM jsonb_array_elements(json_items) AS entry(value)
        )
    ) THEN
        RAISE EXCEPTION 'Authorization scope.items must exactly match normalized authorization scope items';
    END IF;

    RETURN NULL;
END;
$assert_authorization_scope_items$;

CREATE CONSTRAINT TRIGGER sync_authorizations_scope_items_complete_deferred
AFTER INSERT ON public.sync_authorizations
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION public.assert_sync_authorization_scope_items_at_commit();

CREATE CONSTRAINT TRIGGER sync_authorization_scope_items_complete_deferred
AFTER INSERT ON public.sync_authorization_scope_items
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION public.assert_sync_authorization_scope_items_at_commit();

CREATE FUNCTION public.validate_sync_authorization_application_item()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $validate_applied_item$
DECLARE
    auth_kind TEXT;
BEGIN
    SELECT a.authorization_kind INTO auth_kind
    FROM public.sync_authorizations a
    WHERE a.id = NEW.authorization_id AND a.source_id = NEW.source_id
      AND a.manifest_id = NEW.manifest_id;
    IF auth_kind IS NULL THEN
        RAISE EXCEPTION 'Applied item must match its authorization and manifest';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM public.sync_authorization_applications a
        WHERE a.id = NEW.application_id AND a.authorization_id = NEW.authorization_id
          AND a.source_id = NEW.source_id AND a.manifest_id = NEW.manifest_id
    ) THEN
        RAISE EXCEPTION 'Applied item must be recorded under its matching application';
    END IF;
    RETURN NEW;
END;
$validate_applied_item$;

CREATE TRIGGER sync_authorization_application_items_validate
BEFORE INSERT ON public.sync_authorization_application_items
FOR EACH ROW EXECUTE FUNCTION public.validate_sync_authorization_application_item();

-- An application's JSON projection may be a subset of its authorization, but
-- it must be exactly the subset represented by its normalized application
-- rows.  As above, an empty application scope is expressed as {"items": []}.
CREATE FUNCTION public.assert_sync_authorization_application_items_at_commit()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $assert_application_scope_items$
DECLARE
    checked_application_id UUID;
    json_items JSONB;
    json_item JSONB;
BEGIN
    IF TG_TABLE_NAME = 'sync_authorization_applications' THEN
        checked_application_id := NEW.id;
    ELSE
        checked_application_id := NEW.application_id;
    END IF;

    SELECT a.applied_scope->'items' INTO json_items
    FROM public.sync_authorization_applications a
    WHERE a.id = checked_application_id;

    IF jsonb_typeof(json_items) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'Application applied_scope.items must be an array (use [] for an empty scope)';
    END IF;

    FOR json_item IN SELECT value FROM jsonb_array_elements(json_items)
    LOOP
        IF jsonb_typeof(json_item) <> 'object'
           OR jsonb_typeof(json_item->'item_kind') <> 'string'
           OR jsonb_typeof(json_item->'item_id') <> 'string'
           OR json_item->>'item_kind' NOT IN ('observation', 'group', 'source_record', 'case')
           OR json_item->>'item_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
           OR json_item <> jsonb_build_object(
               'item_kind', json_item->>'item_kind',
               'item_id', json_item->>'item_id'
           ) THEN
            RAISE EXCEPTION 'Application applied_scope.items entries must be {item_kind, item_id} UUID pairs';
        END IF;
    END LOOP;

    IF EXISTS (
        SELECT 1
        FROM jsonb_array_elements(json_items) AS entry(value)
        GROUP BY entry.value->>'item_kind', (entry.value->>'item_id')::uuid
        HAVING count(*) > 1
    ) THEN
        RAISE EXCEPTION 'Application applied_scope.items cannot contain duplicate item_kind/item_id pairs';
    END IF;

    IF EXISTS (
        (
            SELECT entry.value->>'item_kind' AS item_kind,
                   (entry.value->>'item_id')::uuid AS item_id
            FROM jsonb_array_elements(json_items) AS entry(value)
            EXCEPT
            SELECT ai.item_kind, ai.item_id
            FROM public.sync_authorization_application_items ai
            WHERE ai.application_id = checked_application_id
        )
        UNION ALL
        (
            SELECT ai.item_kind, ai.item_id
            FROM public.sync_authorization_application_items ai
            WHERE ai.application_id = checked_application_id
            EXCEPT
            SELECT entry.value->>'item_kind',
                   (entry.value->>'item_id')::uuid
            FROM jsonb_array_elements(json_items) AS entry(value)
        )
    ) THEN
        RAISE EXCEPTION 'Application applied_scope.items must exactly match normalized application items';
    END IF;

    RETURN NULL;
END;
$assert_application_scope_items$;

CREATE CONSTRAINT TRIGGER sync_authorization_applications_items_complete_deferred
AFTER INSERT ON public.sync_authorization_applications
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION public.assert_sync_authorization_application_items_at_commit();

CREATE CONSTRAINT TRIGGER sync_authorization_application_items_complete_deferred
AFTER INSERT ON public.sync_authorization_application_items
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION public.assert_sync_authorization_application_items_at_commit();

CREATE TRIGGER sync_authorization_scope_items_immutable
BEFORE UPDATE OR DELETE ON public.sync_authorization_scope_items
FOR EACH ROW EXECUTE FUNCTION public.reject_new_staging_history_mutation();
CREATE TRIGGER sync_authorization_application_items_immutable
BEFORE UPDATE OR DELETE ON public.sync_authorization_application_items
FOR EACH ROW EXECUTE FUNCTION public.reject_new_staging_history_mutation();

-- Authorization is durable before application. A later lock acquisition may
-- advance the fencing token, so application validates its fresh token while
-- the immutable authorization remains bound to run/manifest/revision/scope.
CREATE FUNCTION public.require_source_lock_for_running_run()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $require_run_lock$
BEGIN
    IF NEW.status IN ('pending', 'running') THEN
        IF NEW.fencing_token IS NULL OR NOT EXISTS (
            SELECT 1 FROM public.source_sync_state s
            WHERE s.source_id = NEW.source_id
              AND s.fencing_token = NEW.fencing_token
              AND s.lock_backend_pid = pg_backend_pid()
              AND EXISTS (
                  SELECT 1 FROM pg_locks l
                  WHERE l.locktype = 'advisory' AND l.pid = pg_backend_pid() AND l.granted
                    AND l.classid = ((s.lock_key >> 32) & 4294967295)::oid
                    AND l.objid = (s.lock_key & 4294967295)::oid AND l.objsubid = 1
              )
        ) THEN
            RAISE EXCEPTION 'A pending/running sync_run must be created or updated under its current source lock';
        END IF;
    END IF;
    RETURN NEW;
END;
$require_run_lock$;

CREATE TRIGGER sync_runs_source_lock_guard
BEFORE INSERT OR UPDATE OF status, fencing_token ON public.sync_runs
FOR EACH ROW EXECUTE FUNCTION public.require_source_lock_for_running_run();

CREATE FUNCTION public.guard_source_sync_run_capture()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $guard_run_capture$
DECLARE
    observed_count BIGINT;
    distinct_header_count BIGINT;
    empty_header_count BIGINT;
BEGIN
    IF (NEW.capture_state IS DISTINCT FROM OLD.capture_state
        OR NEW.reconciliation_state IS DISTINCT FROM OLD.reconciliation_state
        OR NEW.snapshot_checksum IS DISTINCT FROM OLD.snapshot_checksum
        OR NEW.manifest_checksum IS DISTINCT FROM OLD.manifest_checksum
        OR NEW.baseline_revision IS DISTINCT FROM OLD.baseline_revision
        OR NEW.snapshot_headers IS DISTINCT FROM OLD.snapshot_headers
        OR NEW.snapshot_width IS DISTINCT FROM OLD.snapshot_width
        OR NEW.schema_version IS DISTINCT FROM OLD.schema_version
        OR NEW.render_option IS DISTINCT FROM OLD.render_option
        OR NEW.snapshot_row_count IS DISTINCT FROM OLD.snapshot_row_count)
       AND NOT EXISTS (
           SELECT 1 FROM public.source_sync_state s
           WHERE s.source_id = NEW.source_id
             AND s.lock_backend_pid = pg_backend_pid()
             AND s.fencing_token = NEW.fencing_token
             AND EXISTS (
                 SELECT 1 FROM pg_locks l
                 WHERE l.locktype = 'advisory' AND l.pid = pg_backend_pid() AND l.granted
                   AND l.classid = ((s.lock_key >> 32) & 4294967295)::oid
                   AND l.objid = (s.lock_key & 4294967295)::oid AND l.objsubid = 1
             )
       ) THEN
        RAISE EXCEPTION 'Capture and reconciliation state changes require the current source lock';
    END IF;
    IF OLD.capture_state = 'captured' AND (
        NEW.capture_state IS DISTINCT FROM OLD.capture_state
        OR NEW.snapshot_checksum IS DISTINCT FROM OLD.snapshot_checksum
        OR NEW.snapshot_headers IS DISTINCT FROM OLD.snapshot_headers
        OR NEW.snapshot_width IS DISTINCT FROM OLD.snapshot_width
        OR NEW.schema_version IS DISTINCT FROM OLD.schema_version
        OR NEW.render_option IS DISTINCT FROM OLD.render_option
        OR NEW.snapshot_row_count IS DISTINCT FROM OLD.snapshot_row_count
        OR NEW.captured_at IS DISTINCT FROM OLD.captured_at
    ) THEN
        RAISE EXCEPTION 'A committed capture is immutable and cannot be partially replaced';
    END IF;
    IF NEW.capture_state = 'captured' AND OLD.capture_state <> 'captured' THEN
        SELECT count(DISTINCT value), count(*) FILTER (WHERE value = '')
        INTO distinct_header_count, empty_header_count
        FROM jsonb_array_elements_text(NEW.snapshot_headers) AS header(value);
        IF distinct_header_count <> NEW.snapshot_width OR empty_header_count > 0 THEN
            RAISE EXCEPTION 'Cannot finalize capture with empty or duplicate headers';
        END IF;
        SELECT count(*) INTO observed_count FROM public.source_observations
        WHERE sync_run_id = NEW.id;
        IF observed_count <> NEW.snapshot_row_count THEN
            RAISE EXCEPTION 'Cannot finalize capture: expected % observations, found %', NEW.snapshot_row_count, observed_count;
        END IF;
    END IF;
    IF NEW.reconciliation_state IN ('pending', 'reconciled') AND NEW.capture_state <> 'captured' THEN
        RAISE EXCEPTION 'An uncaptured run cannot enter reconciliation';
    END IF;
    RETURN NEW;
END;
$guard_run_capture$;

CREATE TRIGGER sync_runs_capture_guard
BEFORE UPDATE ON public.sync_runs
FOR EACH ROW EXECUTE FUNCTION public.guard_source_sync_run_capture();

CREATE FUNCTION public.guard_source_observation_insert()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $guard_observation$
DECLARE
    run_row public.sync_runs%ROWTYPE;
BEGIN
    SELECT * INTO run_row FROM public.sync_runs
    WHERE id = NEW.sync_run_id AND source_id = NEW.source_id;
    IF NOT FOUND OR run_row.capture_state <> 'capturing'
       OR run_row.snapshot_headers IS DISTINCT FROM NEW.raw_headers
       OR run_row.snapshot_width IS DISTINCT FROM NEW.row_width
       OR run_row.schema_version IS DISTINCT FROM NEW.schema_version
       OR run_row.render_option IS DISTINCT FROM NEW.render_option THEN
        RAISE EXCEPTION 'Observation does not match the active capture transaction and run schema';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM public.source_sync_state s
        WHERE s.source_id = NEW.source_id AND s.lock_backend_pid = pg_backend_pid()
          AND EXISTS (
              SELECT 1 FROM pg_locks l
              WHERE l.locktype = 'advisory' AND l.pid = pg_backend_pid() AND l.granted
                AND l.classid = ((s.lock_key >> 32) & 4294967295)::oid
                AND l.objid = (s.lock_key & 4294967295)::oid AND l.objsubid = 1
          )
    ) THEN
        RAISE EXCEPTION 'Observation capture requires the source advisory lock';
    END IF;
    RETURN NEW;
END;
$guard_observation$;

CREATE TRIGGER source_observations_capture_guard
BEFORE INSERT ON public.source_observations
FOR EACH ROW EXECUTE FUNCTION public.guard_source_observation_insert();

CREATE FUNCTION public.assert_observation_capture_committed_complete()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $assert_capture_complete$
DECLARE
    run_row public.sync_runs%ROWTYPE;
    observed_count BIGINT;
BEGIN
    SELECT * INTO run_row FROM public.sync_runs
    WHERE id = NEW.sync_run_id AND source_id = NEW.source_id;
    SELECT count(*) INTO observed_count FROM public.source_observations
    WHERE sync_run_id = NEW.sync_run_id AND source_id = NEW.source_id;
    IF NOT FOUND OR run_row.capture_state <> 'captured'
       OR observed_count <> run_row.snapshot_row_count
       OR run_row.snapshot_checksum IS NULL THEN
        RAISE EXCEPTION 'Observation rows may commit only as a complete, checksummed capture';
    END IF;
    RETURN NULL;
END;
$assert_capture_complete$;

CREATE CONSTRAINT TRIGGER source_observations_complete_at_commit
AFTER INSERT ON public.source_observations
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION public.assert_observation_capture_committed_complete();

CREATE FUNCTION public.guard_source_reconciliation_case()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $guard_case$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'Reconciliation cases cannot be deleted';
    END IF;
    IF TG_OP = 'UPDATE' THEN
        IF NEW.source_id IS DISTINCT FROM OLD.source_id
           OR NEW.case_key IS DISTINCT FROM OLD.case_key
           OR NEW.case_fingerprint IS DISTINCT FROM OLD.case_fingerprint
           OR NEW.opened_run_id IS DISTINCT FROM OLD.opened_run_id
           OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
            RAISE EXCEPTION 'Case identity and opening provenance are immutable';
        END IF;
        IF OLD.state <> 'open' OR NEW.state NOT IN ('resolved', 'closed') THEN
            RAISE EXCEPTION 'Resolved or closed cases cannot be rewritten or reopened';
        END IF;
    END IF;
    RETURN NEW;
END;
$guard_case$;

CREATE TRIGGER source_reconciliation_cases_guard
BEFORE UPDATE OR DELETE ON public.source_reconciliation_cases
FOR EACH ROW EXECUTE FUNCTION public.guard_source_reconciliation_case();

CREATE FUNCTION public.guard_source_baseline_revision_insert()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $guard_baseline_revision$
DECLARE
    state_row public.source_sync_state%ROWTYPE;
BEGIN
    SELECT * INTO state_row FROM public.source_sync_state
    WHERE source_id = NEW.source_id FOR UPDATE;
    IF NOT FOUND
       OR (NEW.revision_kind <> 'bootstrap' AND
           (NEW.revision <> state_row.current_baseline_revision + 1
            OR NEW.parent_revision IS DISTINCT FROM state_row.current_baseline_revision))
       OR (NEW.revision_kind = 'bootstrap' AND
           (NEW.revision <> 0 OR state_row.current_baseline_revision <> 0
            OR state_row.lock_backend_pid IS NOT NULL)) THEN
        RAISE EXCEPTION 'Baseline revisions must advance exactly once from the current source revision';
    END IF;
    IF NEW.revision_kind <> 'bootstrap'
       AND state_row.lock_backend_pid IS DISTINCT FROM pg_backend_pid() THEN
        RAISE EXCEPTION 'Baseline revision requires the current source-lock session';
    END IF;
    IF NEW.revision_kind <> 'bootstrap' AND NOT EXISTS (
        SELECT 1 FROM pg_locks l
        WHERE l.locktype = 'advisory' AND l.pid = pg_backend_pid() AND l.granted
          AND l.classid = ((state_row.lock_key >> 32) & 4294967295)::oid
          AND l.objid = (state_row.lock_key & 4294967295)::oid AND l.objsubid = 1
    ) THEN
        RAISE EXCEPTION 'Baseline revision requires the live source advisory lock';
    END IF;
    IF NEW.revision_kind = 'sync_application' AND NOT EXISTS (
        SELECT 1 FROM public.sync_authorizations a
        WHERE a.id = NEW.authorization_id AND a.source_id = NEW.source_id
          AND a.manifest_id = NEW.manifest_id
    ) THEN
        RAISE EXCEPTION 'Sync baseline revision must reference authorization for the same manifest';
    END IF;
    IF NEW.revision_kind = 'reconciliation' AND NOT EXISTS (
        SELECT 1 FROM public.source_reconciliation_manifests m
        WHERE m.id = NEW.manifest_id AND m.source_id = NEW.source_id
          AND m.baseline_revision = NEW.parent_revision
          AND m.baseline_revision_after_reconciliation = NEW.revision
    ) THEN
        RAISE EXCEPTION 'Reconciliation revision must match the manifest baseline transition';
    END IF;
    IF NEW.revision_kind <> 'bootstrap'
       AND NEW.fencing_token IS DISTINCT FROM state_row.fencing_token THEN
        RAISE EXCEPTION 'Baseline revision must record the current source fencing token';
    END IF;
    RETURN NEW;
END;
$guard_baseline_revision$;

CREATE TRIGGER source_baseline_revision_insert_guard
BEFORE INSERT ON public.source_baseline_revisions
FOR EACH ROW EXECUTE FUNCTION public.guard_source_baseline_revision_insert();

CREATE FUNCTION public.assert_source_baseline_revision_current_at_commit()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $assert_revision_current$
DECLARE
    current_revision BIGINT;
BEGIN
    SELECT current_baseline_revision INTO current_revision
    FROM public.source_sync_state WHERE source_id = NEW.source_id;
    IF current_revision IS DISTINCT FROM NEW.revision THEN
        RAISE EXCEPTION 'A baseline revision must become the current revision in the same transaction';
    END IF;
    RETURN NULL;
END;
$assert_revision_current$;

CREATE CONSTRAINT TRIGGER source_baseline_revision_current_deferred
AFTER INSERT ON public.source_baseline_revisions
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION public.assert_source_baseline_revision_current_at_commit();

-- Track latest content version independently from last_seen_run_id. Pointer FK
-- ensures the version belongs to this source record; trigger disallows rewind.
ALTER TABLE public.source_records ADD COLUMN latest_version_id UUID;
ALTER TABLE public.source_record_versions
    ADD CONSTRAINT source_record_versions_id_source_record_unique
    UNIQUE (id, source_id, source_record_id);
ALTER TABLE public.source_records
    ADD CONSTRAINT source_records_latest_version_fk
    FOREIGN KEY (latest_version_id, source_id, id)
    REFERENCES public.source_record_versions (id, source_id, source_record_id)
    DEFERRABLE INITIALLY DEFERRED;

CREATE FUNCTION public.guard_source_record_latest_version()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $guard_latest_version$
DECLARE
    old_run_time TIMESTAMPTZ;
    new_run_time TIMESTAMPTZ;
BEGIN
    IF NEW.latest_version_id IS NOT DISTINCT FROM OLD.latest_version_id THEN
        RETURN NEW;
    END IF;
    IF NEW.latest_version_id IS NULL THEN
        RAISE EXCEPTION 'latest_version_id cannot be cleared';
    END IF;
    SELECT r.started_at INTO new_run_time
    FROM public.source_record_versions v
    JOIN public.sync_runs r ON r.id = v.sync_run_id AND r.source_id = v.source_id
    WHERE v.id = NEW.latest_version_id AND v.source_id = NEW.source_id
      AND v.source_record_id = NEW.id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'latest_version_id must reference a version of this source record';
    END IF;
    IF OLD.latest_version_id IS NOT NULL THEN
        SELECT r.started_at INTO old_run_time
        FROM public.source_record_versions v
        JOIN public.sync_runs r ON r.id = v.sync_run_id AND r.source_id = v.source_id
        WHERE v.id = OLD.latest_version_id;
        IF new_run_time < old_run_time THEN
            RAISE EXCEPTION 'latest_version_id cannot move backwards in run time';
        END IF;
    END IF;
    RETURN NEW;
END;
$guard_latest_version$;

CREATE TRIGGER source_records_latest_version_guard
BEFORE UPDATE OF latest_version_id ON public.source_records
FOR EACH ROW EXECUTE FUNCTION public.guard_source_record_latest_version();

-- Preserve the newest already reconstructed legacy version as the baseline
-- pointer; its incomplete fidelity metadata is not changed or upgraded.
WITH latest_legacy_version AS (
    SELECT DISTINCT ON (v.source_record_id, v.source_id)
           v.source_record_id, v.source_id, v.id
    FROM public.source_record_versions v
    WHERE v.source_observation_id IS NULL
    ORDER BY v.source_record_id, v.source_id,
             v.observed_at DESC, v.created_at DESC, v.id DESC
)
UPDATE public.source_records sr
SET latest_version_id = latest.id
FROM latest_legacy_version latest
WHERE sr.id = latest.source_record_id
  AND sr.source_id = latest.source_id
  AND sr.latest_version_id IS NULL;

CREATE FUNCTION public.guard_source_record_version_insert()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $guard_version_insert$
DECLARE
    observation public.source_observations%ROWTYPE;
    current_resolution UUID;
    latest_hash TEXT;
BEGIN
    IF NEW.source_observation_id IS NULL THEN
        RAISE EXCEPTION 'New source versions must reference an immutable observation; legacy rows remain untouched';
    END IF;
    SELECT * INTO observation FROM public.source_observations
    WHERE id = NEW.source_observation_id AND source_id = NEW.source_id
      AND sync_run_id = NEW.sync_run_id;
    IF NOT FOUND OR NEW.raw_headers IS NOT NULL OR NEW.raw_values IS NOT NULL
       OR NEW.raw_hash IS DISTINCT FROM observation.raw_hash
       OR NEW.capture_origin <> 'google_sheets_api'
       OR NEW.fidelity_status <> 'complete'
       OR NEW.value_render_option <> observation.render_option THEN
        RAISE EXCEPTION 'Modern version payload and provenance must exactly match its immutable observation';
    END IF;
    SELECT resolution_event_id INTO current_resolution
    FROM public.source_observation_identity_current
    WHERE observation_id = NEW.source_observation_id
      AND source_id = NEW.source_id AND source_record_id = NEW.source_record_id;
    IF current_resolution IS DISTINCT FROM NEW.identity_resolution_id THEN
        RAISE EXCEPTION 'Modern version must reference the current resolution event for its observation';
    END IF;
    SELECT v.raw_hash INTO latest_hash
    FROM public.source_records sr
    JOIN public.source_record_versions v
      ON v.id = sr.latest_version_id
     AND v.source_id = sr.source_id
     AND v.source_record_id = sr.id
    WHERE sr.id = NEW.source_record_id AND sr.source_id = NEW.source_id;
    IF latest_hash IS NOT NULL AND latest_hash = NEW.raw_hash THEN
        RAISE EXCEPTION 'UNCHANGED content must not create a new source_record_version';
    END IF;
    RETURN NEW;
END;
$guard_version_insert$;

CREATE TRIGGER source_record_versions_observation_guard
BEFORE INSERT ON public.source_record_versions
FOR EACH ROW EXECUTE FUNCTION public.guard_source_record_version_insert();

-- Keep run projection aligned with the immutable manifest. Application status
-- is intentionally not stored in sync_runs: each authorization has its own
-- optional, unique application row and can be applied partially/independently.
CREATE FUNCTION public.record_manifest_on_run()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $record_manifest$
BEGIN
    UPDATE public.sync_runs
    SET reconciliation_state = 'reconciled',
        manifest_checksum = NEW.manifest_checksum,
        baseline_revision = NEW.baseline_revision,
        reconciled_at = NEW.created_at,
        heartbeat_at = now()
    WHERE id = NEW.sync_run_id AND source_id = NEW.source_id;
    RETURN NULL;
END;
$record_manifest$;

CREATE TRIGGER source_reconciliation_manifest_updates_run
AFTER INSERT ON public.source_reconciliation_manifests
FOR EACH ROW EXECUTE FUNCTION public.record_manifest_on_run();

-- RLS on every new private table. No policies or grants are created for the
-- operator here; anon/authenticated never receive staging access.
ALTER TABLE public.source_sync_state ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.source_baseline_revisions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.source_observations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.source_reconciliation_manifests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.source_observation_groups ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.source_observation_group_members ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.source_reconciliation_cases ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.source_reconciliation_case_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.source_identity_resolutions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.source_observation_identity_current ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_authorizations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_authorization_applications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_authorization_scope_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_authorization_application_items ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.source_sync_state, public.source_baseline_revisions,
    public.source_observations, public.source_reconciliation_manifests,
    public.source_observation_groups, public.source_observation_group_members,
    public.source_reconciliation_cases, public.source_reconciliation_case_events,
    public.source_identity_resolutions, public.source_observation_identity_current,
    public.sync_authorizations, public.sync_authorization_applications,
    public.sync_authorization_scope_items, public.sync_authorization_application_items
FROM PUBLIC, anon, authenticated;

REVOKE EXECUTE ON FUNCTION public.acquire_source_sync_lock(UUID) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.release_source_sync_lock(UUID, BIGINT) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.assert_source_observation_group_shape() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.validate_source_reconciliation_manifest() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.validate_source_identity_resolution() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.project_current_source_identity_resolution() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.guard_current_observation_identity_projection() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.assert_open_case_has_one_current_card(UUID) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.enforce_open_case_current_card() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.protect_staged_reconciliation_case_link() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.record_reconciliation_case_event() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.reject_new_staging_history_mutation() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.protect_source_sync_state() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.validate_sync_authorization() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.validate_sync_authorization_application() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.record_manifest_on_run() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.initialize_source_sync_state() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.advance_baseline_for_human_resolution() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.validate_sync_authorization_scope_item() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.validate_sync_authorization_application_item() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.assert_sync_authorization_scope_items_at_commit() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.assert_sync_authorization_application_items_at_commit() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.guard_source_sync_run_capture() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.guard_source_observation_insert() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.guard_source_reconciliation_case() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.guard_source_baseline_revision_insert() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.guard_source_record_latest_version() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.guard_source_record_version_insert() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.require_source_lock_for_running_run() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.assert_observation_capture_committed_complete() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.assert_source_baseline_revision_current_at_commit() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.assert_sync_authorization_application_at_commit() FROM PUBLIC, anon, authenticated;

COMMIT;
