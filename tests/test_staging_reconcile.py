from __future__ import annotations

import json
import unittest
from pathlib import Path
from unittest.mock import patch

from staging.reconcile import (
    ChangeKind,
    CapturedRow,
    HashContentMismatchError,
    HeaderMismatchError,
    IncompleteSnapshotError,
    KnownMissingOccurrence,
    RenderOptionError,
    Snapshot,
    SnapshotIntegrityError,
    capture_snapshot,
    hash_row,
    inspect_headers,
    reconcile_snapshots,
    serialize_row,
)


TEST_WIDTH = 34
HEADERS = tuple(f"column_{index:02d}" for index in range(TEST_WIDTH))
MODE = "FORMATTED_VALUE"


def row(label: str, *, tail: str = "") -> list[str]:
    values = [""] * TEST_WIDTH
    values[0] = label
    values[-1] = tail
    return values


def snapshot(
    rows: list[list[str]],
    *,
    keys: dict[int, str] | None = None,
    headers: tuple[str, ...] = HEADERS,
    complete: bool = True,
    render_option: str = MODE,
):
    return capture_snapshot(
        headers,
        rows,
        expected_headers=HEADERS,
        complete=complete,
        render_option=render_option,
        row_external_keys=keys,
    )


class _ConstantHash:
    def hexdigest(self) -> str:
        return "f" * 64


class CaptureAndSchemaTests(unittest.TestCase):
    def test_hash_serialization_is_deterministic_and_preserves_unicode(self):
        values = tuple(["á", ""] + [""] * 32)
        encoded = serialize_row(HEADERS, values, render_option=MODE)
        self.assertIn("á".encode("utf-8"), encoded)
        self.assertEqual(hash_row(HEADERS, values, render_option=MODE), hash_row(HEADERS, values, render_option=MODE))
        # No Unicode normalization: these visually similar strings remain distinct.
        decomposed = tuple(["a\u0301", ""] + [""] * 32)
        self.assertNotEqual(
            hash_row(HEADERS, values, render_option=MODE),
            hash_row(HEADERS, decomposed, render_option=MODE),
        )

    def test_snapshot_hash_is_deterministic_and_order_sensitive(self):
        first = snapshot([row("a"), row("b")])
        same = snapshot([row("a"), row("b")])
        reordered = snapshot([row("b"), row("a")])
        self.assertEqual(first.snapshot_hash, same.snapshot_hash)
        self.assertNotEqual(first.snapshot_hash, reordered.snapshot_hash)

    def test_padding_does_not_alter_values_already_present(self):
        source = ["  leading/trailing  ", "á", "", "0"]
        captured = snapshot([source]).rows[0].values
        self.assertEqual(captured[:4], tuple(source))
        self.assertEqual(captured[4:], ("",) * 30)

    def test_api_omitted_trailing_cells_are_padded(self):
        self.assertEqual(snapshot([["value"]]).rows[0].values, ("value",) + ("",) * 33)

    def test_empty_rows_are_excluded_and_keep_physical_row_offsets(self):
        result = snapshot([[], ["", ""], ["  "]])
        self.assertEqual(len(result.rows), 1)
        self.assertEqual(result.rows[0].values[0], "  ")
        self.assertEqual(result.rows[0].source_row_number, 4)

    def test_explicit_none_is_rejected_instead_of_collapsing_to_empty(self):
        with self.assertRaisesRegex(SnapshotIntegrityError, "None is rejected"):
            snapshot([["value", None]])  # type: ignore[list-item]

    def test_numbers_and_booleans_are_rejected_for_formatted_value(self):
        for invalid in (7, True, 1.25):
            with self.subTest(invalid=invalid):
                with self.assertRaises(SnapshotIntegrityError):
                    snapshot([["value", invalid]])  # type: ignore[list-item]

    def test_incomplete_snapshot_is_rejected(self):
        with self.assertRaises(IncompleteSnapshotError):
            snapshot([], complete=False)

    def test_manual_snapshot_cannot_claim_incomplete_data(self):
        with self.assertRaises(IncompleteSnapshotError):
            Snapshot(headers=HEADERS, rows=(), render_option=MODE, complete=False)

    def test_only_explicit_supported_render_option_is_accepted(self):
        with self.assertRaises(RenderOptionError):
            snapshot([["x"]], render_option="UNFORMATTED_VALUE")
        with self.assertRaises(RenderOptionError):
            serialize_row(HEADERS, tuple(row("x")), render_option="FORMULA")
        with self.assertRaises(RenderOptionError):
            Snapshot(HEADERS, (), [], True)  # type: ignore[arg-type]
        with self.assertRaises(RenderOptionError):
            serialize_row(HEADERS, tuple(row("x")), render_option=[])  # type: ignore[arg-type]

    def test_malformed_capture_inputs_raise_module_errors(self):
        with self.assertRaises(SnapshotIntegrityError):
            capture_snapshot(34, [], expected_headers=HEADERS, complete=True, render_option=MODE)  # type: ignore[arg-type]
        with self.assertRaises(SnapshotIntegrityError):
            capture_snapshot(HEADERS, None, expected_headers=HEADERS, complete=True, render_option=MODE)  # type: ignore[arg-type]
        with self.assertRaises(SnapshotIntegrityError):
            capture_snapshot(HEADERS, [42], expected_headers=HEADERS, complete=True, render_option=MODE)  # type: ignore[list-item]

    def test_manual_snapshot_checks_row_hash_and_width(self):
        values = tuple(row("x"))
        bad_row = CapturedRow(2, values, "0" * 64, "key")
        with self.assertRaises(SnapshotIntegrityError):
            Snapshot(HEADERS, (bad_row,), MODE, True)
        short_row = CapturedRow(2, values[:-1], "0" * 64, "key")
        with self.assertRaises(SnapshotIntegrityError):
            Snapshot(HEADERS, (short_row,), MODE, True)

    def test_manual_snapshot_rejects_duplicate_external_keys(self):
        first_values = tuple(row("a"))
        second_values = tuple(row("b"))
        first = CapturedRow(2, first_values, hash_row(HEADERS, first_values, render_option=MODE), "same-key")
        second = CapturedRow(3, second_values, hash_row(HEADERS, second_values, render_option=MODE), "same-key")
        with self.assertRaisesRegex(SnapshotIntegrityError, "unique within a snapshot"):
            Snapshot(HEADERS, (first, second), MODE, True)

    def test_empty_and_repeated_headers_are_reported_not_rewritten(self):
        empty = list(HEADERS)
        empty[2] = ""
        report = inspect_headers(empty, HEADERS)
        self.assertEqual(report.empty_positions, (3,))
        with self.assertRaises(HeaderMismatchError) as caught:
            snapshot([row("x")], headers=tuple(empty))
        self.assertEqual(caught.exception.report.empty_positions, (3,))

        repeated = list(HEADERS)
        repeated[4] = repeated[3]
        report = inspect_headers(repeated, HEADERS)
        self.assertEqual(report.repeated_values, (HEADERS[3],))
        with self.assertRaises(HeaderMismatchError):
            snapshot([row("x")], headers=tuple(repeated))

    def test_reordered_headers_are_reported_and_rejected(self):
        reordered = list(HEADERS)
        reordered[0], reordered[1] = reordered[1], reordered[0]
        report = inspect_headers(reordered, HEADERS)
        self.assertTrue(report.reordered)
        self.assertFalse(report.added_values)
        self.assertFalse(report.removed_values)
        with self.assertRaises(HeaderMismatchError) as caught:
            snapshot([row("x")], headers=tuple(reordered))
        self.assertTrue(caught.exception.report.reordered)

    def test_added_and_removed_headers_are_reported(self):
        added = (*HEADERS[:-1], "new_column")
        report = inspect_headers(added, HEADERS)
        self.assertEqual(report.added_values, ("new_column",))
        self.assertEqual(report.removed_values, (HEADERS[-1],))
        self.assertTrue(report.count_mismatch is False)  # same width, different schema

        removed = HEADERS[:-1]
        report = inspect_headers(removed, HEADERS)
        self.assertTrue(report.count_mismatch)
        self.assertEqual(report.removed_values, (HEADERS[-1],))

    def test_expected_schema_must_have_unique_nonempty_headers(self):
        invalid = list(HEADERS)
        invalid[5] = ""
        with self.assertRaises(HeaderMismatchError):
            capture_snapshot(invalid, [], expected_headers=invalid, complete=True, render_option=MODE)

    def test_reconciler_supports_a_35_column_schema(self):
        # Synthetic test-only header proves width is generic; it is not claimed to
        # be present in the real source.
        headers_35 = (*HEADERS, "test_only_width_probe")
        values_35 = ["entry"] + [""] * 34
        result = capture_snapshot(
            headers_35,
            [values_35],
            expected_headers=headers_35,
            expected_width=35,
            complete=True,
            render_option=MODE,
        )
        self.assertEqual(len(result.headers), 35)
        self.assertEqual(len(result.rows[0].values), 35)

    def test_source_config_has_34_valid_headers_and_is_accepted_by_reconciler(self):
        path = (
            Path(__file__).parents[1]
            / "staging"
            / "sources"
            / "entrenamientos-2024-i.v1.json"
        )
        config = json.loads(path.read_text(encoding="utf-8"))
        manual_headers = [
            "title", "fecha", "diapositiva", "mocion", "idioma",
            "Alta De Gobierno", "Alta De Oposición", "Baja De Gobierno", "Baja De Oposición",
            "PM", "PM_spks", "VPM", "VPM_spks", "LO", "LO_spks", "VLO", "VLO_spks",
            "MG", "MG_spks", "GW", "GW_spks", "MO", "MO_spks", "OW", "OW_spks",
            "primero", "segundo", "tercero", "cuarto", "chair", "panelistas", "url",
            "estado_extraccion", "error_extraccion",
        ]
        self.assertEqual(config["schema_version"], 1)
        self.assertEqual(config["source_id"], "entrenamientos-2024-i")
        self.assertEqual(config["spreadsheet_id"], "1PYshdWiIQB_YFa4XSU7pPoK7pXjYxXWRajfVFP5xPiw")
        self.assertEqual(config["worksheet_gid"], 1237167953)
        self.assertEqual(config["worksheet_name"], "Debates")
        self.assertEqual(config["render_option"], MODE)
        self.assertEqual(config["width"], 34)
        self.assertEqual(config["headers"], manual_headers)
        self.assertEqual(len(config["headers"]), 34)
        self.assertEqual(config["width"], len(config["headers"]))
        self.assertEqual(len(set(config["headers"])), 34)
        self.assertTrue(all(header != "" for header in config["headers"]))
        self.assertTrue(config["header_provenance"]["provided_manually"])
        self.assertEqual(config["header_provenance"]["google_sheets_validation"], "pending")
        accepted = capture_snapshot(
            config["headers"],
            [["test row"]],
            expected_headers=config["headers"],
            expected_width=config["width"],
            complete=True,
            render_option=config["render_option"],
        )
        self.assertEqual(len(accepted.headers), 34)
        self.assertEqual(len(accepted.rows[0].values), 34)


class ReconciliationTests(unittest.TestCase):
    def test_first_capture_creates_one_version_per_occurrence(self):
        result = reconcile_snapshots(None, snapshot([row("a"), row("b")]))
        self.assertEqual(len(result.of_kind(ChangeKind.NEW)), 2)
        self.assertEqual(result.versions_to_create, 2)

    def test_identical_second_capture_has_content_match_and_zero_versions(self):
        old = snapshot([row("a"), row("b")], keys={2: "occ-a", 3: "occ-b"})
        result = reconcile_snapshots(old, snapshot([row("a"), row("b")]))
        self.assertEqual(len(result.of_kind(ChangeKind.UNCHANGED)), 2)
        self.assertEqual(len(result.content_matches), 2)
        self.assertEqual({item.external_key for item in result.identity_associations}, {"occ-a", "occ-b"})
        self.assertEqual(result.versions_to_create, 0)

    def test_single_cell_change_is_candidate_without_identity_transfer(self):
        old = snapshot([row("old")], keys={2: "original-key"})
        result = reconcile_snapshots(old, snapshot([row("new")]))
        change = result.of_kind(ChangeKind.MODIFIED_CANDIDATE)[0]
        self.assertEqual(change.possible_previous_keys, ("original-key",))
        self.assertEqual(change.external_keys, ())
        self.assertEqual(result.identity_associations, ())
        self.assertTrue(change.requires_review)
        self.assertEqual(change.versions_to_create, 1)

    def test_current_observation_cannot_supply_a_row_number_based_key(self):
        old = snapshot([row("same")], keys={2: "old-key"})
        current_with_key = snapshot([row("same")], keys={2: "guessed-key"})
        with self.assertRaisesRegex(SnapshotIntegrityError, "Current observations must not carry"):
            reconcile_snapshots(old, current_with_key)

    def test_reconcile_rejects_unvalidated_snapshot_arguments(self):
        with self.assertRaises(SnapshotIntegrityError):
            reconcile_snapshots(None, object())  # type: ignore[arg-type]

    def test_multiple_same_position_changes_remain_ambiguous(self):
        old = snapshot([row("old-a"), row("old-b")], keys={2: "key-a", 3: "key-b"})
        result = reconcile_snapshots(old, snapshot([row("new-a"), row("new-b")]))
        self.assertEqual(result.of_kind(ChangeKind.MODIFIED_CANDIDATE), ())
        ambiguity = result.of_kind(ChangeKind.AMBIGUOUS)[0]
        self.assertEqual(ambiguity.previous_rows, (2, 3))
        self.assertEqual(ambiguity.current_rows, (2, 3))
        self.assertEqual(result.identity_associations, ())

    def test_inserted_and_deleted_unique_rows(self):
        old = snapshot([row("a"), row("b")], keys={2: "a-key", 3: "b-key"})
        inserted = reconcile_snapshots(old, snapshot([row("a"), row("new"), row("b")]))
        self.assertEqual(len(inserted.of_kind(ChangeKind.NEW)), 1)
        self.assertEqual(len(inserted.of_kind(ChangeKind.UNCHANGED)), 2)
        deleted = reconcile_snapshots(old, snapshot([row("a")]))
        self.assertEqual(deleted.of_kind(ChangeKind.MISSING)[0].external_keys, ("b-key",))

    def test_reorder_uses_content_not_row_number(self):
        old = snapshot([row("a"), row("b"), row("c")], keys={2: "a", 3: "b", 4: "c"})
        result = reconcile_snapshots(old, snapshot([row("c"), row("a"), row("b")]))
        self.assertEqual(len(result.of_kind(ChangeKind.UNCHANGED)), 3)
        self.assertEqual(result.versions_to_create, 0)

    def test_two_identical_rows_same_positions_do_not_assign_keys_by_ordinal(self):
        old = snapshot([row("same"), row("same")], keys={2: "key-1", 3: "key-2"})
        result = reconcile_snapshots(old, snapshot([row("same"), row("same")]))
        self.assertEqual(len(result.content_matches), 1)
        self.assertEqual(result.content_matches[0].multiplicity_delta, 0)
        self.assertEqual(len(result.of_kind(ChangeKind.AMBIGUOUS)), 1)
        self.assertEqual(result.identity_associations, ())
        self.assertEqual(result.of_kind(ChangeKind.AMBIGUOUS)[0].external_keys, ())
        self.assertEqual(set(result.of_kind(ChangeKind.AMBIGUOUS)[0].possible_previous_keys), {"key-1", "key-2"})
        self.assertEqual(result.versions_to_create, 0)

    def test_same_duplicates_reordered_do_not_reassign_keys_or_create_versions(self):
        old = snapshot([row("same"), row("other"), row("same")], keys={2: "dup-a", 3: "other", 4: "dup-b"})
        result = reconcile_snapshots(old, snapshot([row("same"), row("same"), row("other")]))
        duplicate_change = next(
            change for change in result.of_kind(ChangeKind.AMBIGUOUS)
            if change.previous_count == 2
        )
        self.assertEqual(duplicate_change.multiplicity_delta, 0)
        self.assertEqual(duplicate_change.external_keys, ())
        associated = {item.external_key for item in result.identity_associations}
        self.assertEqual(associated, {"other"})
        self.assertNotIn("dup-a", associated)
        self.assertNotIn("dup-b", associated)
        self.assertEqual(result.versions_to_create, 0)

    def test_increased_duplicate_multiplicity_reports_delta_without_key_transfer(self):
        old = snapshot([row("same")], keys={2: "old-key"})
        result = reconcile_snapshots(old, snapshot([row("same"), row("same")]))
        change = result.of_kind(ChangeKind.AMBIGUOUS)[0]
        self.assertEqual((change.previous_count, change.current_count, change.multiplicity_delta), (1, 2, 1))
        self.assertEqual(change.external_keys, ())
        self.assertEqual(result.identity_associations, ())
        self.assertEqual(result.versions_to_create, 1)  # one additional observed occurrence

    def test_decreased_duplicate_multiplicity_reports_delta_without_key_transfer(self):
        old = snapshot([row("same"), row("same")], keys={2: "old-a", 3: "old-b"})
        result = reconcile_snapshots(old, snapshot([row("same")]))
        change = result.of_kind(ChangeKind.AMBIGUOUS)[0]
        self.assertEqual((change.previous_count, change.current_count, change.multiplicity_delta), (2, 1, -1))
        self.assertFalse(change.old_occurrences_become_missing)
        self.assertEqual(change.external_keys, ())
        self.assertEqual(result.identity_associations, ())
        self.assertEqual(result.versions_to_create, 0)

    def test_present_and_historically_missing_duplicates_are_counted_together(self):
        old = snapshot([row("same")], keys={2: "currently-present"})
        historical = snapshot([row("same")], keys={2: "historically-missing"}).rows[0]
        result = reconcile_snapshots(
            old,
            snapshot([row("same"), row("same")]),
            known_missing=[KnownMissingOccurrence("historically-missing", historical)],
        )
        change = result.of_kind(ChangeKind.AMBIGUOUS)[0]
        self.assertEqual(
            (change.previous_count, change.current_count, change.multiplicity_delta),
            (2, 2, 0),
        )
        self.assertEqual(change.external_keys, ())
        self.assertEqual(
            set(change.possible_previous_keys),
            {"currently-present", "historically-missing"},
        )
        self.assertEqual(result.identity_associations, ())
        self.assertEqual(result.versions_to_create, 0)

    def test_modified_row_next_to_duplicate_group_never_receives_duplicate_keys(self):
        old = snapshot(
            [row("old-motion"), row("dupe"), row("dupe")],
            keys={2: "motion-key", 3: "duplicate-a", 4: "duplicate-b"},
        )
        result = reconcile_snapshots(
            old, snapshot([row("new-motion"), row("dupe"), row("dupe")])
        )
        self.assertEqual(len(result.of_kind(ChangeKind.MODIFIED_CANDIDATE)), 1)
        duplicate = next(
            change for change in result.of_kind(ChangeKind.AMBIGUOUS)
            if change.previous_count == 2
        )
        self.assertEqual(duplicate.multiplicity_delta, 0)
        self.assertEqual(duplicate.external_keys, ())
        self.assertEqual(result.identity_associations, ())
        self.assertEqual(result.versions_to_create, 1)

    def test_insertion_before_modified_row_keeps_unmatched_group_ambiguous(self):
        old = snapshot([row("anchor"), row("old-motion")], keys={2: "anchor-key", 3: "old-key"})
        current = snapshot([row("inserted"), row("anchor"), row("new-motion")])
        result = reconcile_snapshots(old, current)
        self.assertEqual(len(result.of_kind(ChangeKind.AMBIGUOUS)), 1)
        change = result.of_kind(ChangeKind.AMBIGUOUS)[0]
        self.assertEqual(change.possible_previous_keys, ("old-key",))
        self.assertEqual(change.external_keys, ())
        self.assertEqual(result.identity_associations[0].external_key, "anchor-key")
        self.assertNotIn("old-key", {item.external_key for item in result.identity_associations})

    def test_partial_reorder_with_modified_row_keeps_edit_as_review_candidate(self):
        old = snapshot([row("a"), row("b"), row("old-c")], keys={2: "a-key", 3: "b-key", 4: "c-key"})
        current = snapshot([row("b"), row("a"), row("new-c")])
        result = reconcile_snapshots(old, current)
        candidate = result.of_kind(ChangeKind.MODIFIED_CANDIDATE)[0]
        self.assertEqual(candidate.possible_previous_keys, ("c-key",))
        self.assertEqual(candidate.external_keys, ())
        self.assertEqual({item.external_key for item in result.identity_associations}, {"a-key", "b-key"})

    def test_disappearance_alongside_insertion_does_not_transfer_identity(self):
        old = snapshot([row("gone"), row("retained")], keys={2: "gone-key", 3: "retained-key"})
        result = reconcile_snapshots(old, snapshot([row("inserted"), row("retained")]))
        candidate = result.of_kind(ChangeKind.MODIFIED_CANDIDATE)[0]
        self.assertEqual(candidate.possible_previous_keys, ("gone-key",))
        self.assertEqual(candidate.external_keys, ())
        self.assertEqual(result.identity_associations[0].external_key, "retained-key")

    def test_reappearance_with_an_active_duplicate_is_ambiguous(self):
        active = snapshot([row("same")], keys={2: "active-key"})
        historical_missing_row = snapshot([row("same")]).rows[0]
        result = reconcile_snapshots(
            active,
            snapshot([row("same"), row("same")]),
            known_missing=[KnownMissingOccurrence("missing-key", historical_missing_row)],
        )
        change = result.of_kind(ChangeKind.AMBIGUOUS)[0]
        self.assertEqual((change.previous_count, change.current_count), (2, 2))
        self.assertEqual(change.external_keys, ())
        self.assertEqual(result.identity_associations, ())
        self.assertEqual(result.versions_to_create, 0)

    def test_identical_snapshot_with_multiple_duplicate_groups_is_ambiguous_without_versions(self):
        old = snapshot(
            [row("a"), row("a"), row("b"), row("b")],
            keys={2: "a-1", 3: "a-2", 4: "b-1", 5: "b-2"},
        )
        current = snapshot([row("b"), row("a"), row("b"), row("a")])
        result = reconcile_snapshots(old, current)
        ambiguous_groups = result.of_kind(ChangeKind.AMBIGUOUS)
        self.assertEqual(len(ambiguous_groups), 2)
        self.assertTrue(all(change.multiplicity_delta == 0 for change in ambiguous_groups))
        self.assertTrue(all(change.external_keys == () for change in ambiguous_groups))
        self.assertEqual(result.identity_associations, ())
        self.assertEqual(result.versions_to_create, 0)

    def test_first_seen_duplicate_group_preserves_each_version_but_no_identity_pairing(self):
        result = reconcile_snapshots(None, snapshot([row("same"), row("same")]))
        self.assertEqual(len(result.of_kind(ChangeKind.AMBIGUOUS)), 1)
        self.assertEqual(result.of_kind(ChangeKind.AMBIGUOUS)[0].current_count, 2)
        self.assertEqual(result.of_kind(ChangeKind.AMBIGUOUS)[0].external_keys, ())
        self.assertEqual(result.versions_to_create, 2)

    def test_hash_match_with_different_serialized_content_is_rejected(self):
        old_values = tuple(row("old"))
        new_values = tuple(row("new"))
        # Simulate a digest collision while manually constructing Snapshots that
        # each pass their own hash-integrity validation under that digest function.
        with patch("staging.reconcile.hashlib.sha256", side_effect=lambda _data: _ConstantHash()):
            collision_old = Snapshot(
                HEADERS,
                (CapturedRow(2, old_values, hash_row(HEADERS, old_values, render_option=MODE)),),
                MODE,
                True,
            )
            collision_new = Snapshot(
                HEADERS,
                (CapturedRow(2, new_values, hash_row(HEADERS, new_values, render_option=MODE)),),
                MODE,
                True,
            )
            self.assertEqual(collision_old.rows[0].content_hash, collision_new.rows[0].content_hash)
            with self.assertRaises(HashContentMismatchError):
                reconcile_snapshots(collision_old, collision_new)

    def test_hash_claim_in_manual_snapshot_must_match_serialized_values(self):
        invalid_row = CapturedRow(2, tuple(row("x")), "f" * 64, "key")
        with self.assertRaises(SnapshotIntegrityError):
            Snapshot(HEADERS, (invalid_row,), MODE, True)

    def test_unique_exact_reappearance_preserves_identity(self):
        prior = snapshot([row("return")], keys={2: "durable"})
        absent = snapshot([])
        missing = KnownMissingOccurrence("durable", prior.rows[0])
        result = reconcile_snapshots(absent, snapshot([row("return")]), known_missing=[missing])
        self.assertEqual(len(result.of_kind(ChangeKind.REAPPEARED)), 1)
        self.assertEqual(result.identity_associations[0].external_key, "durable")
        self.assertEqual(result.versions_to_create, 0)

    def test_known_missing_key_cannot_also_be_active_in_previous_snapshot(self):
        previous = snapshot([row("same")], keys={2: "shared-key"})
        known_missing = KnownMissingOccurrence("shared-key", previous.rows[0])
        with self.assertRaisesRegex(SnapshotIntegrityError, "cannot be both active"):
            reconcile_snapshots(
                previous,
                snapshot([row("same")]),
                known_missing=[known_missing],
            )

    def test_ambiguous_duplicate_reappearance_has_no_key_transfer_or_fictitious_version(self):
        prior = snapshot([row("return"), row("return")], keys={2: "old-a", 3: "old-b"})
        absent = snapshot([])
        known = [KnownMissingOccurrence(key, source_row) for key, source_row in zip(("old-a", "old-b"), prior.rows)]
        result = reconcile_snapshots(absent, snapshot([row("return"), row("return")]), known_missing=known)
        self.assertEqual(len(result.of_kind(ChangeKind.AMBIGUOUS)), 1)
        self.assertEqual(result.identity_associations, ())
        self.assertEqual(result.versions_to_create, 0)

    def test_reappearance_against_multiple_missing_ids_is_ambiguous(self):
        prior = snapshot([row("return")])
        row_data = prior.rows[0]
        missing = [
            KnownMissingOccurrence("missing-1", row_data),
            KnownMissingOccurrence("missing-2", row_data),
        ]
        result = reconcile_snapshots(snapshot([]), snapshot([row("return")]), known_missing=missing)
        self.assertEqual(len(result.of_kind(ChangeKind.AMBIGUOUS)), 1)
        self.assertEqual(result.identity_associations, ())

    def test_render_contract_mismatch_is_rejected(self):
        old = snapshot([row("x")])
        # Snapshot validation rejects an unsupported render mode before it can be
        # compared; the field is not silently ignored by hashing/reconciliation.
        with self.assertRaises(RenderOptionError):
            Snapshot(HEADERS, old.rows, "UNFORMATTED_VALUE", True)


if __name__ == "__main__":
    unittest.main()
