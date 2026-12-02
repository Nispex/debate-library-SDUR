-- =========================================================
-- DEBATE LIBRARY
-- Initial schema migration
-- =========================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ---------------------------------------------------------
-- 1. Debate formats
-- ---------------------------------------------------------

CREATE TABLE public.debate_formats (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    code TEXT NOT NULL UNIQUE,
    name TEXT NOT NULL,
    description TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------
-- 2. Sides / benches
-- A side belongs to a debate format.
-- BP: AG, AO, BG, BO.
-- ---------------------------------------------------------

CREATE TABLE public.debate_sides (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    format_id UUID NOT NULL
        REFERENCES public.debate_formats(id) ON DELETE RESTRICT,
    code TEXT NOT NULL,
    name TEXT NOT NULL,

    UNIQUE (format_id, code),
    UNIQUE (id, format_id)
);

-- ---------------------------------------------------------
-- 3. Speaking positions
-- A position belongs to a format and optionally to a side.
-- ---------------------------------------------------------

CREATE TABLE public.speaking_positions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    format_id UUID NOT NULL
        REFERENCES public.debate_formats(id) ON DELETE RESTRICT,
    side_id UUID,
    code TEXT NOT NULL,
    name TEXT NOT NULL,
    description TEXT,

    UNIQUE (format_id, code),
    UNIQUE (id, format_id),

    FOREIGN KEY (side_id, format_id)
        REFERENCES public.debate_sides(id, format_id)
        ON DELETE RESTRICT
);

-- ---------------------------------------------------------
-- 4. Persons
-- ---------------------------------------------------------

CREATE TABLE public.persons (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    canonical_name TEXT NOT NULL,
    avatar_url TEXT,
    country_code CHAR(2),
    institution TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT persons_country_code_check
        CHECK (
            country_code IS NULL
            OR country_code ~ '^[A-Z]{2}$'
        ),

    CONSTRAINT persons_canonical_name_not_empty
        CHECK (length(trim(canonical_name)) > 0)
);

CREATE INDEX persons_canonical_name_idx
    ON public.persons (lower(canonical_name));

-- ---------------------------------------------------------
-- 5. Person aliases
-- Keep original spelling; canonicalization happens in importer.
-- ---------------------------------------------------------

CREATE TABLE public.person_aliases (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    person_id UUID NOT NULL
        REFERENCES public.persons(id) ON DELETE RESTRICT,
    alias TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT person_aliases_alias_not_empty
        CHECK (length(trim(alias)) > 0)
);

CREATE UNIQUE INDEX person_aliases_normalized_unique
    ON public.person_aliases (
        person_id,
        lower(trim(alias))
    );

CREATE INDEX person_aliases_person_id_idx
    ON public.person_aliases (person_id);


-- ---------------------------------------------------------
-- 6. Debates
-- ---------------------------------------------------------

CREATE TABLE public.debates (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    format_id UUID NOT NULL
        REFERENCES public.debate_formats(id) ON DELETE RESTRICT,

    debate_date DATE,
    motion TEXT,
    slide TEXT,
    language TEXT,

    video_url TEXT,

    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    UNIQUE (id, format_id),

    CONSTRAINT debates_language_check
        CHECK (
            language IS NULL
            OR language IN ('es', 'en')
        ),

    CONSTRAINT debates_motion_not_empty
        CHECK (
            motion IS NULL
            OR length(trim(motion)) > 0
        ),

    CONSTRAINT debates_video_url_not_empty
        CHECK (
            video_url IS NULL
            OR length(trim(video_url)) > 0
        )
);

CREATE INDEX debates_date_idx
    ON public.debates (debate_date DESC);

CREATE INDEX debates_format_idx
    ON public.debates (format_id);


-- ---------------------------------------------------------
-- 7. Participations
-- One row per speaking position.
-- The same person may occupy multiple positions on the same side.
-- ---------------------------------------------------------

CREATE TABLE public.participations (
    debate_id UUID NOT NULL,
    format_id UUID NOT NULL,
    position_id UUID NOT NULL,
    person_id UUID NOT NULL
        REFERENCES public.persons(id) ON DELETE RESTRICT,

    speaker_points INTEGER,

    PRIMARY KEY (debate_id, position_id),

    FOREIGN KEY (debate_id, format_id)
        REFERENCES public.debates(id, format_id)
        ON DELETE RESTRICT,

    FOREIGN KEY (position_id, format_id)
        REFERENCES public.speaking_positions(id, format_id)
        ON DELETE RESTRICT,

    CONSTRAINT participations_points_check
        CHECK (
            speaker_points IS NULL
            OR speaker_points BETWEEN 50 AND 99
        )
);

CREATE INDEX participations_person_idx
    ON public.participations (person_id);

CREATE INDEX participations_position_idx
    ON public.participations (position_id);

-- ---------------------------------------------------------
-- 8. Adjudications
-- A person can have only one adjudication role per debate.
-- ---------------------------------------------------------

CREATE TABLE public.adjudications (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    debate_id UUID NOT NULL
        REFERENCES public.debates(id) ON DELETE RESTRICT,

    person_id UUID NOT NULL
        REFERENCES public.persons(id) ON DELETE RESTRICT,

    role TEXT NOT NULL,

    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT adjudications_role_check
        CHECK (role IN ('CHAIR', 'PANEL', 'TRAINEE')),

    UNIQUE (debate_id, person_id)
);

CREATE UNIQUE INDEX adjudications_one_chair_per_debate
    ON public.adjudications (debate_id)
    WHERE role = 'CHAIR';

CREATE INDEX adjudications_person_idx
    ON public.adjudications (person_id);

-- ---------------------------------------------------------
-- 9. Debate outcomes
-- One row per side with known or partially known result data.
-- placement: known finishing position, if available.
-- advanced: known qualification status, if available.
-- ---------------------------------------------------------

CREATE TABLE public.debate_outcomes (
    debate_id UUID NOT NULL,
    format_id UUID NOT NULL,
    side_id UUID NOT NULL,

    placement INTEGER,
    advanced BOOLEAN,

    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    PRIMARY KEY (debate_id, side_id),

    FOREIGN KEY (debate_id, format_id)
        REFERENCES public.debates(id, format_id)
        ON DELETE RESTRICT,

    FOREIGN KEY (side_id, format_id)
        REFERENCES public.debate_sides(id, format_id)
        ON DELETE RESTRICT,

    CONSTRAINT debate_outcomes_placement_check
        CHECK (placement IS NULL OR placement > 0)
);

CREATE UNIQUE INDEX debate_outcomes_unique_placement
    ON public.debate_outcomes (debate_id, placement)
    WHERE placement IS NOT NULL;

CREATE INDEX debate_outcomes_side_idx
    ON public.debate_outcomes (side_id);


-- ---------------------------------------------------------
-- 10. Participation and adjudication integrity
-- Serialize checks by locking the parent debate row.
-- ---------------------------------------------------------

CREATE OR REPLACE FUNCTION public.validate_participation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    target_side_id UUID;
BEGIN
    IF TG_OP = 'UPDATE' AND (
        NEW.debate_id IS DISTINCT FROM OLD.debate_id
        OR NEW.position_id IS DISTINCT FROM OLD.position_id
    ) THEN
        RAISE EXCEPTION
            'To change a participation position or debate, delete and reinsert it';
    END IF;
    -- Serialize changes affecting the same debate.
    PERFORM 1
    FROM public.debates
    WHERE id = NEW.debate_id
    FOR UPDATE;

    SELECT side_id
    INTO target_side_id
    FROM public.speaking_positions
    WHERE id = NEW.position_id
        AND format_id = NEW.format_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Invalid speaking position for debate format';
    END IF;

    -- A person cannot be an adjudicator and a speaker
    -- in the same debate.
    IF EXISTS (
        SELECT 1
        FROM public.adjudications a
        WHERE a.debate_id = NEW.debate_id
            AND a.person_id = NEW.person_id
    ) THEN
        RAISE EXCEPTION
            'A person cannot adjudicate and speak in the same debate';
    END IF;

    -- A person may double within one side, but cannot
    -- represent two different sides in the same debate.
    IF EXISTS (
        SELECT 1
        FROM public.participations p
        JOIN public.speaking_positions sp
            ON sp.id = p.position_id
        WHERE p.debate_id = NEW.debate_id
            AND p.person_id = NEW.person_id
            AND p.position_id <> NEW.position_id
            AND sp.side_id IS DISTINCT FROM target_side_id
    ) THEN
        RAISE EXCEPTION
            'A person cannot speak for opposing sides in the same debate';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER participations_validate
BEFORE INSERT OR UPDATE
ON public.participations
FOR EACH ROW
EXECUTE FUNCTION public.validate_participation();


CREATE OR REPLACE FUNCTION public.validate_adjudication()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'UPDATE' AND (
        NEW.debate_id IS DISTINCT FROM OLD.debate_id
        OR NEW.person_id IS DISTINCT FROM OLD.person_id
    ) THEN
        RAISE EXCEPTION
            'To change an adjudication assignment, delete and reinsert it';
    END IF;
    PERFORM 1
    FROM public.debates
    WHERE id = NEW.debate_id
    FOR UPDATE;

    -- A person cannot be both speaker and adjudicator.
    IF EXISTS (
        SELECT 1
        FROM public.participations p
        WHERE p.debate_id = NEW.debate_id
            AND p.person_id = NEW.person_id
    ) THEN
        RAISE EXCEPTION
            'A person cannot adjudicate and speak in the same debate';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER adjudications_validate
BEFORE INSERT OR UPDATE
ON public.adjudications
FOR EACH ROW
EXECUTE FUNCTION public.validate_adjudication();


-- ---------------------------------------------------------
-- Require exactly one Chair per debate at transaction end
-- ---------------------------------------------------------


CREATE OR REPLACE FUNCTION public.ensure_debate_has_chair()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    target_debate_id UUID;
BEGIN
    IF TG_TABLE_NAME = 'debates' THEN
        target_debate_id := NEW.id;

    ELSIF TG_OP = 'DELETE' THEN
        target_debate_id := OLD.debate_id;

    ELSE
        target_debate_id := NEW.debate_id;
    END IF;

    -- A deleted debate no longer needs a Chair.
    IF NOT EXISTS (
        SELECT 1
        FROM public.debates
        WHERE id = target_debate_id
    ) THEN
        RETURN NULL;
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public.adjudications
        WHERE debate_id = target_debate_id
          AND role = 'CHAIR'
    ) THEN
        RAISE EXCEPTION
            'Debate % must have exactly one Chair',
            target_debate_id;
    END IF;

    RETURN NULL;
END;
$$;


CREATE CONSTRAINT TRIGGER debates_require_chair
AFTER INSERT OR UPDATE
ON public.debates
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW
EXECUTE FUNCTION public.ensure_debate_has_chair();


CREATE CONSTRAINT TRIGGER adjudications_require_chair
AFTER INSERT OR UPDATE OR DELETE
ON public.adjudications
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW
EXECUTE FUNCTION public.ensure_debate_has_chair();


-- ---------------------------------------------------------
-- 11. Sources
-- One row per spreadsheet / worksheet.
-- ---------------------------------------------------------

CREATE TABLE public.sources (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    name TEXT NOT NULL,
    spreadsheet_id TEXT NOT NULL,
    worksheet_name TEXT NOT NULL,

    column_mapping JSONB NOT NULL DEFAULT '{}'::jsonb,
    is_active BOOLEAN NOT NULL DEFAULT TRUE,

    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    UNIQUE (spreadsheet_id, worksheet_name)
);

-- ---------------------------------------------------------
-- 12. Sync runs
-- No auth dependency in this initial version.
-- started_by is optional descriptive metadata.
-- ---------------------------------------------------------

CREATE TABLE public.sync_runs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    source_id UUID NOT NULL
        REFERENCES public.sources(id) ON DELETE RESTRICT,

    started_by TEXT,
    status TEXT NOT NULL DEFAULT 'pending',

    started_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    completed_at TIMESTAMPTZ,

    rows_read INTEGER NOT NULL DEFAULT 0,
    rows_inserted INTEGER NOT NULL DEFAULT 0,
    rows_updated INTEGER NOT NULL DEFAULT 0,
    rows_skipped INTEGER NOT NULL DEFAULT 0,
    rows_rejected INTEGER NOT NULL DEFAULT 0,

    error_summary JSONB NOT NULL DEFAULT '[]'::jsonb,

    CONSTRAINT sync_runs_status_check
        CHECK (
            status IN (
                'pending',
                'running',
                'completed',
                'completed_with_errors',
                'failed'
            )
        ),

    CONSTRAINT sync_runs_counters_check
        CHECK (
            rows_read >= 0
            AND rows_inserted >= 0
            AND rows_updated >= 0
            AND rows_skipped >= 0
            AND rows_rejected >= 0
        )
);

ALTER TABLE public.sync_runs
ADD CONSTRAINT sync_runs_id_source_unique
UNIQUE (id, source_id);

CREATE INDEX sync_runs_source_idx
    ON public.sync_runs (source_id, started_at DESC);

-- ---------------------------------------------------------
-- 13. Source records
-- Records linking imported spreadsheet rows to canonical debates.
-- external_key must be stable within a source.
-- ---------------------------------------------------------

CREATE TABLE public.source_records (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    source_id UUID NOT NULL
        REFERENCES public.sources(id) ON DELETE RESTRICT,

    debate_id UUID
        REFERENCES public.debates(id) ON DELETE RESTRICT,

    external_key TEXT NOT NULL,
    source_row_number INTEGER,

    row_hash TEXT,
    raw_data JSONB NOT NULL,

    last_seen_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    UNIQUE (source_id, external_key),

    CONSTRAINT source_records_row_number_check
        CHECK (
            source_row_number IS NULL
            OR source_row_number > 0
        )
);

CREATE INDEX source_records_debate_idx
    ON public.source_records (debate_id);

-- ---------------------------------------------------------
-- 14. Staged records
-- Rows awaiting validation, matching, or manual resolution.
-- ---------------------------------------------------------

CREATE TABLE public.staged_records (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),

    sync_run_id UUID NOT NULL,
    source_id UUID NOT NULL,

    FOREIGN KEY (sync_run_id, source_id)
        REFERENCES public.sync_runs(id, source_id)
        ON DELETE RESTRICT,

    source_row_number INTEGER,
    external_key TEXT,

    raw_data JSONB NOT NULL,
    normalized_data JSONB,

    validation_errors JSONB NOT NULL DEFAULT '[]'::jsonb,
    validation_warnings JSONB NOT NULL DEFAULT '[]'::jsonb,

    status TEXT NOT NULL DEFAULT 'pending',

    matched_debate_id UUID
        REFERENCES public.debates(id) ON DELETE RESTRICT,

    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT staged_records_status_check
        CHECK (
            status IN (
                'pending',
                'valid',
                'rejected',
                'matched',
                'imported'
            )
        ),

    CONSTRAINT staged_records_row_number_check
        CHECK (
            source_row_number IS NULL
            OR source_row_number > 0
        )
);

CREATE INDEX staged_records_run_idx
    ON public.staged_records (sync_run_id);

CREATE INDEX staged_records_source_status_idx
    ON public.staged_records (source_id, status);


-- ---------------------------------------------------------
-- 15. Seed BP format, sides, and speaking positions
-- ---------------------------------------------------------

INSERT INTO public.debate_formats (code, name, description)
VALUES (
    'BP',
    'British Parliamentary',
    'Four-team parliamentary debate format.'
)
ON CONFLICT (code) DO NOTHING;


-- BP sides
INSERT INTO public.debate_sides (format_id, code, name)
SELECT f.id, s.code, s.name
FROM public.debate_formats f
CROSS JOIN (
    VALUES
        ('AG', 'Alta de Gobierno'),
        ('AO', 'Alta de Oposición'),
        ('BG', 'Baja de Gobierno'),
        ('BO', 'Baja de Oposición')
) AS s(code, name)
WHERE f.code = 'BP'
ON CONFLICT (format_id, code) DO NOTHING;


-- BP speaking positions
INSERT INTO public.speaking_positions (
    format_id,
    side_id,
    code,
    name
)
SELECT
    f.id,
    s.id,
    p.code,
    p.name
FROM public.debate_formats f
JOIN (
    VALUES
        ('PM',  'AG', 'Primer Ministro'),
        ('VPM', 'AG', 'Vice Primer Ministro'),
        ('LO',  'AO', 'Líder de Oposición'),
        ('VLO', 'AO', 'Vice Líder de Oposición'),
        ('MG',  'BG', 'Miembro de Gobierno'),
        ('GW',  'BG', 'Látigo de Gobierno'),
        ('MO',  'BO', 'Miembro de Oposición'),
        ('OW',  'BO', 'Látigo de Oposición')
) AS p(code, side_code, name)
    ON TRUE
JOIN public.debate_sides s
    ON s.format_id = f.id
    AND s.code = p.side_code
WHERE f.code = 'BP'
ON CONFLICT (format_id, code) DO NOTHING;


-- ---------------------------------------------------------
-- 16. Enable Row Level Security
-- ---------------------------------------------------------

ALTER TABLE public.debate_formats ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.debate_sides ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.speaking_positions ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.persons ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.person_aliases ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.debates ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.participations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.adjudications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.debate_outcomes ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.sources ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sync_runs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.source_records ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.staged_records ENABLE ROW LEVEL SECURITY;


-- ---------------------------------------------------------
-- 17. Public read-only policies
-- ---------------------------------------------------------

CREATE POLICY "Public can read debate formats"
ON public.debate_formats
FOR SELECT TO anon, authenticated
USING (true);

CREATE POLICY "Public can read debate sides"
ON public.debate_sides
FOR SELECT TO anon, authenticated
USING (true);

CREATE POLICY "Public can read speaking positions"
ON public.speaking_positions
FOR SELECT TO anon, authenticated
USING (true);

CREATE POLICY "Public can read persons"
ON public.persons
FOR SELECT TO anon, authenticated
USING (true);

CREATE POLICY "Public can read person aliases"
ON public.person_aliases
FOR SELECT TO anon, authenticated
USING (true);

CREATE POLICY "Public can read debates"
ON public.debates
FOR SELECT TO anon, authenticated
USING (true);

CREATE POLICY "Public can read participations"
ON public.participations
FOR SELECT TO anon, authenticated
USING (true);

CREATE POLICY "Public can read adjudications"
ON public.adjudications
FOR SELECT TO anon, authenticated
USING (true);

CREATE POLICY "Public can read debate outcomes"
ON public.debate_outcomes
FOR SELECT TO anon, authenticated
USING (true);


-- No policies are created for sources, sync_runs,
-- source_records, or staged_records.
-- RLS therefore denies access to anon/authenticated.


-- ---------------------------------------------------------
-- 18. Explicit grants
-- ---------------------------------------------------------

GRANT SELECT ON
    public.debate_formats,
    public.debate_sides,
    public.speaking_positions,
    public.persons,
    public.person_aliases,
    public.debates,
    public.participations,
    public.adjudications,
    public.debate_outcomes
TO anon, authenticated;

REVOKE INSERT, UPDATE, DELETE, TRUNCATE
ON
    public.debate_formats,
    public.debate_sides,
    public.speaking_positions,
    public.persons,
    public.person_aliases,
    public.debates,
    public.participations,
    public.adjudications,
    public.debate_outcomes
FROM anon, authenticated;

REVOKE ALL ON
    public.sources,
    public.sync_runs,
    public.source_records,
    public.staged_records
FROM anon, authenticated;

-- ---------------------------------------------------------
-- Automatically update updated_at
-- ---------------------------------------------------------

CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.updated_at = now();
    RETURN NEW;
END;
$$;

CREATE TRIGGER persons_set_updated_at
BEFORE UPDATE ON public.persons
FOR EACH ROW
EXECUTE FUNCTION public.set_updated_at();

CREATE TRIGGER debates_set_updated_at
BEFORE UPDATE ON public.debates
FOR EACH ROW
EXECUTE FUNCTION public.set_updated_at();

CREATE TRIGGER sources_set_updated_at
BEFORE UPDATE ON public.sources
FOR EACH ROW
EXECUTE FUNCTION public.set_updated_at();

CREATE TRIGGER source_records_set_updated_at
BEFORE UPDATE ON public.source_records
FOR EACH ROW
EXECUTE FUNCTION public.set_updated_at();

CREATE TRIGGER staged_records_set_updated_at
BEFORE UPDATE ON public.staged_records
FOR EACH ROW
EXECUTE FUNCTION public.set_updated_at();
