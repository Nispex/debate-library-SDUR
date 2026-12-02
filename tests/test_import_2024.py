import json
import unittest
from pathlib import Path

from scripts.import_2024 import build_rpc_payload, transform


REPORT = Path(__file__).parents[1] / "staging/reports/debate_2024_exploratory_report.json"


class ImportTransformTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.report = json.loads(REPORT.read_text(encoding="utf-8"))
        cls.result = transform(cls.report)
        cls.occurrences = {row["occurrence_id"]: row for row in cls.result["occurrences"]}

    def test_exactly_136_unique_stable_occurrence_identities(self):
        ids = [row["occurrence_id"] for row in self.result["occurrences"]]
        self.assertEqual(len(ids), 136)
        self.assertEqual(len(set(ids)), 136)
        for row in self.result["occurrences"]:
            self.assertEqual(row["occurrence_id"], f"{row['source_id']}:{row['source_row_number']}")
            self.assertTrue(row["content_hash"])
            self.assertIn("raw_values", row)

    def test_no_occurrence_is_counted_twice_or_missing(self):
        all_ids = set(self.occurrences)
        candidate_ids = [oid for debate in self.result["canonical_debates"] for oid in debate["occurrence_ids"]]
        self.assertEqual(len(candidate_ids), len(set(candidate_ids)))
        self.assertTrue(set(candidate_ids) <= all_ids)
        indexed = {(row["source_id"], row["source_row_number"]) for row in self.report["records"]}
        observed = {(row["source_id"], row["source_row_number"]) for row in self.result["occurrences"]}
        self.assertEqual(observed, indexed)

    def test_every_debate_candidate_occurrence_is_referenced_exactly_once(self):
        expected = {row["occurrence_id"] for row in self.result["occurrences"]
                    if row["classification"] == "debate_candidate"}
        actual = [oid for debate in self.result["canonical_debates"] for oid in debate["occurrence_ids"]]
        self.assertEqual(set(actual), expected)
        self.assertEqual(len(actual), len(expected))

    def test_five_accepted_candidate_duplicate_groups_retain_occurrences(self):
        accepted = {group["group_id"]: group for group in self.report["duplicate_groups"]
                    if group["classification"] == "candidate_same_canonical_debate"}
        debates = {row["canonical_group"]: row for row in self.result["canonical_debates"] if row["canonical_group"]}
        self.assertEqual(len(accepted), 5)
        self.assertEqual(set(debates), set(accepted))
        for group_id, group in accepted.items():
            expected = {f"{o['source_id']}:{o['source_row_number']}" for o in group["occurrences"]}
            self.assertEqual(set(debates[group_id]["occurrence_ids"]), expected)

    def test_debate_can_be_ready_while_participants_need_review(self):
        self.assertTrue(any(d["resolution"]["debate"] == "ready"
                            and d["resolution"]["participants"] == "needs_review"
                            for d in self.result["canonical_debates"]))

    def test_review_issues_reference_existing_occurrences(self):
        for issue in self.result["review_issues"]:
            self.assertIn(issue["occurrence_id"], self.occurrences)

    def test_identical_runs_are_deterministic(self):
        self.assertEqual(self.result, transform(self.report))

    def test_rpc_payload_counts_keys_relations_and_urls(self):
        payload = build_rpc_payload(self.result, self.report)
        self.assertEqual(len(payload["sources"]), 4)
        self.assertEqual(len({s["source_id"] for s in payload["sources"]}), 4)
        self.assertEqual(len(payload["debates"]), 94)
        self.assertEqual(len({d["canonical_key"] for d in payload["debates"]}), 94)
        self.assertEqual(len(payload["occurrences"]), 136)
        self.assertEqual(len({o["external_key"] for o in payload["occurrences"]}), 136)
        self.assertEqual(sum(o["canonical_key"] is not None for o in payload["occurrences"]), 99)
        self.assertEqual(sum(o["canonical_key"] is None for o in payload["occurrences"]), 37)
        for debate in payload["debates"]:
            self.assertTrue(debate["occurrence_keys"])
            self.assertEqual(debate["primary_video_url"], (debate["video_urls"] or [None])[0])
        self.assertTrue(all("url" in row["raw_data"] for row in payload["occurrences"]))

    def test_group_field_disagreement_creates_issue_without_changing_raw_values(self):
        report = json.loads(json.dumps(self.report))
        group = next(g for g in report["duplicate_groups"]
                     if g["classification"] == "candidate_same_canonical_debate")
        occurrence = group["occurrences"][0]
        record = next(r for r in report["records"] if r["source_id"] == occurrence["source_id"]
                      and r["source_row_number"] == occurrence["source_row_number"])
        original = record["proposed_fields"]["language"]
        record["proposed_fields"]["language"] = "DIFFERENT"
        transformed = transform(report)
        debate = next(d for d in transformed["canonical_debates"] if d["canonical_group"] == group["group_id"])
        self.assertEqual(debate["resolution"]["debate"], "needs_review")
        self.assertIsNone(debate["debate"]["language"])
        self.assertEqual(record["proposed_fields"]["language"], "DIFFERENT")
        issues = [i for i in transformed["review_issues"] if i["scope"] == "duplicate_group"]
        self.assertTrue(issues)
        self.assertEqual(original, self.occurrences[f"{occurrence['source_id']}:{occurrence['source_row_number']}"]["proposed_fields"]["language"])

    def test_candidate_missing_date_or_motion_requires_debate_review(self):
        for missing_field in ("debate_date", "motion"):
            with self.subTest(missing_field=missing_field):
                report = json.loads(json.dumps(self.report))
                record = next(r for r in report["records"] if r["classification"] == "debate_candidate")
                record["proposed_fields"][missing_field] = None
                occurrence_id = f"{record['source_id']}:{record['source_row_number']}"
                result = transform(report)
                debate = next(d for d in result["canonical_debates"] if occurrence_id in d["occurrence_ids"])
                self.assertEqual(debate["resolution"]["debate"], "needs_review")
                issue = next(i for i in result["review_issues"]
                             if i["occurrence_id"] == occurrence_id and i["scope"] == "debate")
                self.assertTrue(any(missing_field in warning for warning in issue["warnings"]))


if __name__ == "__main__":
    unittest.main()
