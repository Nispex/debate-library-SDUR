-- Prepared only. Review and authorize before applying.
-- Import the reviewed 2024 payload atomically using only the initial schema.
BEGIN;

CREATE OR REPLACE FUNCTION public.import_debate_library_2024(p_payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $import_2024$
DECLARE
    v_source jsonb;
    v_debate jsonb;
    v_occurrence jsonb;
    v_source_row public.sources%ROWTYPE;
    v_source_ids jsonb := '{}'::jsonb;
    v_source_id uuid;
    v_format_id uuid;
    v_debate_id uuid;
    v_existing_ids uuid[];
    v_sources integer := 0;
    v_occurrences integer := 0;
    v_linked integer := 0;
    v_unlinked integer := 0;
    v_inserted integer := 0;
    v_reused integer := 0;
    v_keys text[];
    v_allowed constant text[] := ARRAY[
        'entrenamientos-2024-i', 'entrenamientos-intensivos-2024-i',
        'entrenamientos-2024-ii', 'proceso-de-seleccion-2024-ii'
    ];
BEGIN
    IF jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
       OR jsonb_typeof(p_payload->'sources') IS DISTINCT FROM 'array'
       OR jsonb_typeof(p_payload->'debates') IS DISTINCT FROM 'array'
       OR jsonb_typeof(p_payload->'occurrences') IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'Payload must contain sources, debates and occurrences arrays';
    END IF;
    IF jsonb_array_length(p_payload->'sources') <> 4
       OR jsonb_array_length(p_payload->'occurrences') <> 136
       OR jsonb_array_length(p_payload->'debates') <> 94 THEN
        RAISE EXCEPTION 'Expected exactly 4 sources, 94 debates and 136 occurrences';
    END IF;

    IF (SELECT count(DISTINCT value->>'source_id') FROM jsonb_array_elements(p_payload->'sources')) <> 4
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(p_payload->'sources') s(value)
                  WHERE s.value->>'source_id' <> ALL(v_allowed)
                     OR coalesce(s.value->>'spreadsheet_id','') = ''
                     OR coalesce(s.value->>'worksheet_name','') = '') THEN
        RAISE EXCEPTION 'Sources must be four distinct registered 2024 source identities';
    END IF;
    IF (SELECT count(DISTINCT value->>'external_key') FROM jsonb_array_elements(p_payload->'occurrences')) <> 136
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(p_payload->'occurrences') o(value)
                  WHERE coalesce(o.value->>'source_id','') = ''
                     OR coalesce(o.value->>'source_row_number','') !~ '^[1-9][0-9]*$'
                     OR coalesce(o.value->>'content_hash','') !~ '^[0-9a-f]{64}$'
                     OR jsonb_typeof(o.value->'raw_data') IS DISTINCT FROM 'object') THEN
        RAISE EXCEPTION 'Occurrences require unique keys, source rows, hashes and raw_data';
    END IF;
    IF (SELECT count(DISTINCT value->>'canonical_key') FROM jsonb_array_elements(p_payload->'debates')) <> 94
       OR EXISTS (SELECT 1 FROM jsonb_array_elements(p_payload->'debates') d(value)
                  WHERE coalesce(d.value->>'canonical_key','') = ''
                     OR d.value->>'format_code' <> 'BP'
                     OR coalesce(d.value->>'motion','') = ''
                     OR coalesce(d.value->>'debate_date','') !~ '^\d{4}-\d{2}-\d{2}$'
                     OR jsonb_typeof(d.value->'occurrence_keys') IS DISTINCT FROM 'array') THEN
        RAISE EXCEPTION 'Debates require 94 unique keys, BP, ISO dates, motion and occurrence keys';
    END IF;

    -- Validate a one-to-one partition: every source occurrence appears once,
    -- either in exactly one debate occurrence_keys array or as unlinked.
    SELECT array_agg(value->>'external_key') INTO v_keys
    FROM jsonb_array_elements(p_payload->'occurrences');
    IF EXISTS (
        SELECT 1
        FROM jsonb_array_elements(p_payload->'debates') d(value),
             jsonb_array_elements_text(d.value->'occurrence_keys') k(value)
        WHERE NOT (k.value = ANY(v_keys))
    ) OR (
        SELECT count(*) FROM jsonb_array_elements(p_payload->'debates') d(value),
             jsonb_array_elements_text(d.value->'occurrence_keys') k(value)
    ) <> 99 OR (
        SELECT count(DISTINCT k.value) FROM jsonb_array_elements(p_payload->'debates') d(value),
             jsonb_array_elements_text(d.value->'occurrence_keys') k(value)
    ) <> 99 OR EXISTS (
        SELECT 1 FROM jsonb_array_elements(p_payload->'occurrences') o(value)
        WHERE (o.value->>'canonical_key' IS NULL)
          <> NOT EXISTS (
              SELECT 1 FROM jsonb_array_elements(p_payload->'debates') d(value),
                   jsonb_array_elements_text(d.value->'occurrence_keys') k(value)
              WHERE k.value = o.value->>'external_key'
                AND d.value->>'canonical_key' = o.value->>'canonical_key'
          )
    ) THEN
        RAISE EXCEPTION 'Occurrence partition invalid: expected 99 unique linked and 37 unlinked occurrences';
    END IF;

    SELECT id INTO v_format_id FROM public.debate_formats WHERE code = 'BP';
    IF v_format_id IS NULL THEN RAISE EXCEPTION 'BP format reference is missing'; END IF;

    -- A matching worksheet is reusable only if its current name equals the
    -- expected source_id. Never claim a pre-existing unrelated source row.
    FOR v_source IN SELECT value FROM jsonb_array_elements(p_payload->'sources')
    LOOP
        SELECT * INTO v_source_row FROM public.sources
        WHERE spreadsheet_id = v_source->>'spreadsheet_id'
          AND worksheet_name = v_source->>'worksheet_name'
        FOR UPDATE;
        IF FOUND THEN
            IF v_source_row.name IS DISTINCT FROM v_source->>'source_id' THEN
                RAISE EXCEPTION 'Source ownership conflict for spreadsheet %, worksheet %',
                    v_source->>'spreadsheet_id', v_source->>'worksheet_name';
            END IF;
            v_source_id := v_source_row.id;
        ELSE
            INSERT INTO public.sources(name, spreadsheet_id, worksheet_name, column_mapping, is_active)
            VALUES (v_source->>'source_id', v_source->>'spreadsheet_id',
                    v_source->>'worksheet_name',
                    jsonb_build_object('source_id',v_source->>'source_id'), true)
            RETURNING id INTO v_source_id;
        END IF;
        v_source_ids := v_source_ids || jsonb_build_object(v_source->>'source_id', v_source_id);
        v_sources := v_sources + 1;
    END LOOP;

    FOR v_debate IN SELECT value FROM jsonb_array_elements(p_payload->'debates')
    LOOP
        SELECT array_agg(DISTINCT sr.debate_id) FILTER (WHERE sr.debate_id IS NOT NULL)
        INTO v_existing_ids
        FROM public.source_records sr
        JOIN jsonb_array_elements_text(v_debate->'occurrence_keys') k(value)
          ON sr.external_key = k.value
        JOIN public.sources s ON s.id = sr.source_id
        WHERE s.name IN (SELECT value->>'source_id' FROM jsonb_array_elements(p_payload->'sources'));

        IF coalesce(cardinality(v_existing_ids),0) > 1 THEN
            RAISE EXCEPTION 'Ownership conflict: canonical group % points to multiple debates', v_debate->>'canonical_key';
        ELSIF cardinality(v_existing_ids) = 1 THEN
            v_debate_id := v_existing_ids[1];
            -- Existing canonical values may have been manually curated. Reuse
            -- without overwriting and report that this item was preserved.
            v_reused := v_reused + 1;
        ELSE
            INSERT INTO public.debates(format_id, debate_date, motion, slide, language, video_url)
            VALUES (v_format_id, (v_debate->>'debate_date')::date,
                    v_debate->>'motion', nullif(v_debate->>'slide',''),
                    nullif(v_debate->>'language',''),
                    nullif(v_debate->>'primary_video_url',''))
            RETURNING id INTO v_debate_id;
            v_inserted := v_inserted + 1;
        END IF;

        FOR v_occurrence IN
            SELECT value FROM jsonb_array_elements(p_payload->'occurrences')
            WHERE value->>'canonical_key' = v_debate->>'canonical_key'
        LOOP
            v_source_id := (v_source_ids->>(v_occurrence->>'source_id'))::uuid;
            IF v_source_id IS NULL THEN RAISE EXCEPTION 'Occurrence source is not registered'; END IF;
            INSERT INTO public.source_records(source_id, debate_id, external_key,
                source_row_number, row_hash, raw_data)
            VALUES (v_source_id, v_debate_id, v_occurrence->>'external_key',
                (v_occurrence->>'source_row_number')::integer,
                v_occurrence->>'content_hash', v_occurrence->'raw_data')
            ON CONFLICT (source_id, external_key) DO UPDATE SET
                debate_id = EXCLUDED.debate_id,
                source_row_number = EXCLUDED.source_row_number,
                row_hash = EXCLUDED.row_hash,
                raw_data = EXCLUDED.raw_data,
                last_seen_at = now(), updated_at = now()
            WHERE public.source_records.debate_id IS NULL
               OR public.source_records.debate_id = EXCLUDED.debate_id;
            IF NOT FOUND THEN RAISE EXCEPTION 'Occurrence ownership conflict: %', v_occurrence->>'external_key'; END IF;
            v_linked := v_linked + 1;
        END LOOP;
    END LOOP;

    FOR v_occurrence IN
        SELECT value FROM jsonb_array_elements(p_payload->'occurrences')
        WHERE value->>'canonical_key' IS NULL
    LOOP
        v_source_id := (v_source_ids->>(v_occurrence->>'source_id'))::uuid;
        INSERT INTO public.source_records(source_id, debate_id, external_key,
            source_row_number, row_hash, raw_data)
        VALUES (v_source_id, NULL, v_occurrence->>'external_key',
            (v_occurrence->>'source_row_number')::integer,
            v_occurrence->>'content_hash', v_occurrence->'raw_data')
        ON CONFLICT (source_id, external_key) DO UPDATE SET
            source_row_number = EXCLUDED.source_row_number,
            row_hash = EXCLUDED.row_hash, raw_data = EXCLUDED.raw_data,
            last_seen_at = now(), updated_at = now()
        WHERE public.source_records.debate_id IS NULL;
        IF NOT FOUND THEN RAISE EXCEPTION 'Unlinked occurrence already has canonical owner: %', v_occurrence->>'external_key'; END IF;
        v_unlinked := v_unlinked + 1;
    END LOOP;

    v_occurrences := v_linked + v_unlinked;
    IF v_sources <> 4 OR v_linked <> 99 OR v_unlinked <> 37 OR v_occurrences <> 136 THEN
        RAISE EXCEPTION 'Final count mismatch: sources %, linked %, unlinked %, total %',
            v_sources, v_linked, v_unlinked, v_occurrences;
    END IF;
    RETURN jsonb_build_object('sources',v_sources,'occurrences',v_occurrences,
        'linked_occurrences',v_linked,'unlinked_occurrences',v_unlinked,
        'debates_inserted',v_inserted,'debates_reused_preserved',v_reused);
END;
$import_2024$;

REVOKE ALL ON FUNCTION public.import_debate_library_2024(jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.import_debate_library_2024(jsonb) TO service_role;

COMMIT;
