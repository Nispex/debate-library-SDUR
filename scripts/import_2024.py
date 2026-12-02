#!/usr/bin/env python3
"""Transform the reviewed exploratory report and optionally import it."""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parent.parent
REPORT = ROOT / "staging/reports/debate_2024_exploratory_report.json"
INDEX = ROOT / "staging/reports/debate_2024_record_index.csv"
OUT = ROOT / "staging/reports/debate_2024_import.json"
PAYLOAD_OUT = ROOT / "staging/reports/debate_2024_rpc_payload.json"

ROLE_CODES = {"PM", "VPM", "LO", "VLO", "MG", "GW", "MO", "OW"}
PLACEMENTS = ("primero", "segundo", "tercero", "cuarto")


def transform(report: dict) -> dict:
    records = report["records"]
    groups = {g["group_id"]: g for g in report["duplicate_groups"]}
    safe_groups = {
        group_id: group for group_id, group in groups.items()
        if group["classification"] == "candidate_same_canonical_debate"
    }
    occurrence_to_group = {}
    for group_id, group in groups.items():
        for occurrence in group["occurrences"]:
            occurrence_to_group[(occurrence["source_id"], occurrence["source_row_number"])] = group_id

    occurrences = []
    canonical = {}
    review_issues = []
    for row in records:
        occurrence_id = f"{row['source_id']}:{row['source_row_number']}"
        classification = row["classification"]
        f = row["proposed_fields"]
        group_id = row.get("proposed_canonical_group") or occurrence_to_group.get(
            (row["source_id"], row["source_row_number"])
        )
        occurrence = {
            "occurrence_id": occurrence_id,
            "source_id": row["source_id"],
            "source_row_number": row["source_row_number"],
            "content_hash": row["content_hash"],
            "classification": classification,
            "candidate_group_id": group_id,
            "raw_values": row["raw_values"],
            "proposed_fields": f,
        }
        occurrences.append(occurrence)
        if classification == "needs_review":
            review_issues.append({"occurrence_id": occurrence_id, "scope": "record",
                                  "warnings": row["warnings"] or ["Clasificación exploratoria needs_review"]})
        if classification != "debate_candidate":
            continue

        roles = f.get("speaking_roles", {})
        debate_issues = []
        if not f.get("debate_date"):
            debate_issues.append("Falta debate_date requerida para el modelo canónico")
        if not f.get("motion"):
            debate_issues.append("Falta motion requerida para el modelo canónico")
        if debate_issues:
            review_issues.append({"occurrence_id": occurrence_id, "scope": "debate", "warnings": debate_issues})

        child_issues = []
        if roles:
            child_issues.append(("participants", "No crear personas/participaciones sin identidad resuelta"))
        adjudicators = f.get("adjudicators_unparsed", {})
        if any(adjudicators.values()):
            child_issues.append(("adjudicators", "Adjudicadores sin parseo/resolución inequívoca"))
        placements = f.get("placement_fields_unmapped", {})
        if any(placements.values()):
            child_issues.append(("results", "Resultados sin mapeo inequívoco a lado y placement"))
        for scope, warning in child_issues:
            review_issues.append({"occurrence_id": occurrence_id, "scope": scope, "warnings": [warning]})

        # Only the five explicitly accepted duplicate groups are merged.
        key = group_id if group_id in safe_groups else occurrence_id
        target = canonical.setdefault(key, {
            "canonical_group": group_id if group_id in safe_groups else None,
            "debate": {"format_code": "BP", "debate_date": f["debate_date"], "motion": f["motion"],
                       "slide": f.get("slide"), "language": {"EN":"en", "ES":"es"}.get(f.get("language")),
                       "video_url": f.get("video_url")},
            "occurrence_ids": [], "participants": [], "adjudicators": [], "outcomes": [],
            "resolution": {"debate": "needs_review" if debate_issues else "ready",
                           "participants": "needs_review" if roles else "ready",
                           "adjudicators": "needs_review" if any(adjudicators.values()) else "ready",
                           "results": "needs_review" if any(placements.values()) else "ready"},
        })
        target["occurrence_ids"].append(occurrence_id)
        for scope, _ in child_issues:
            target["resolution"][scope] = "needs_review"

    occurrence_ids = [row["occurrence_id"] for row in occurrences]
    occurrence_by_id = {row["occurrence_id"]: row for row in occurrences}
    basic_fields = ("debate_date", "motion", "slide", "language", "video_url")
    # A canonical row is emitted from a multi-source group only when every
    # proposed basic field agrees. Raw values remain untouched in occurrences.
    for debate in canonical.values():
        if not debate["canonical_group"] or len(debate["occurrence_ids"]) < 2:
            continue
        member_fields = {
            occurrence_id: occurrence_by_id[occurrence_id]["proposed_fields"]
            for occurrence_id in debate["occurrence_ids"]
        }
        disagreements = []
        for field in basic_fields:
            values = {json.dumps(fields.get(field), ensure_ascii=False, sort_keys=True) for fields in member_fields.values()}
            if len(values) > 1:
                disagreements.append(field)
                debate["debate"][field] = None
        if disagreements:
            debate["resolution"]["debate"] = "needs_review"
            for occurrence_id in debate["occurrence_ids"]:
                review_issues.append({"occurrence_id": occurrence_id, "scope": "duplicate_group",
                                      "warnings": [f"Discrepancia en campos básicos del grupo: {', '.join(disagreements)}"]})

    # `ready` means the debate's own basic fields passed; related people,
    # adjudications and outcomes have independent resolution states.
    return {"report_version": report["report_version"], "source_totals": report["totals"],
            "occurrences": occurrences, "canonical_debates": list(canonical.values()),
            "review_issues": review_issues,
            "summary": {"occurrences": len(occurrences), "unique_occurrences": len(set(occurrence_ids)),
                        "canonical_debates": len(canonical), "review_issues": len(review_issues),
                        "non_debate_activity": sum(r["classification"] == "non_debate_activity" for r in occurrences),
                        "needs_review_occurrences": sum(r["classification"] == "needs_review" for r in occurrences)}}


def build_rpc_payload(result: dict, report: dict) -> dict:
    """Build the reviewed initial-schema RPC payload without database access."""
    config_dir = ROOT / "staging/sources"
    sources = []
    for path in sorted(config_dir.glob("*.json")):
        config = json.loads(path.read_text(encoding="utf-8"))
        sources.append({"source_id": config["source_id"], "spreadsheet_id": config["spreadsheet_id"],
                        "worksheet_name": config["worksheet_name"]})
    source_order = {source["source_id"]: index for index, source in enumerate(sources)}
    occurrences_by_id = {o["occurrence_id"]: o for o in result["occurrences"]}
    canonical_by_occurrence = {}
    debates = []
    for index, candidate in enumerate(result["canonical_debates"]):
        if candidate["resolution"]["debate"] != "ready":
            continue
        key = candidate["canonical_group"] or candidate["occurrence_ids"][0]
        urls = []
        for oid in sorted(candidate["occurrence_ids"], key=lambda value: (
            source_order[occurrences_by_id[value]["source_id"]],
            occurrences_by_id[value]["source_row_number"],
        )):
            occurrence = occurrences_by_id[oid]
            canonical_by_occurrence[oid] = key
            url = occurrence["proposed_fields"].get("video_url")
            if url and url not in urls:
                urls.append(url)
        debate = candidate["debate"]
        debates.append({"canonical_key": key, "format_code": "BP",
                        "debate_date": debate["debate_date"], "motion": debate["motion"],
                        "slide": debate.get("slide"), "language": debate.get("language"),
                        "primary_video_url": urls[0] if urls else None,
                        "video_urls": urls,
                        "occurrence_keys": [occurrences_by_id[o]["occurrence_id"] for o in candidate["occurrence_ids"]]})
    occurrences = []
    for occurrence in result["occurrences"]:
        oid = occurrence["occurrence_id"]
        occurrences.append({"source_id": occurrence["source_id"],
                            "source_row_number": occurrence["source_row_number"],
                            "external_key": oid, "content_hash": occurrence["content_hash"],
                            "canonical_key": canonical_by_occurrence.get(oid),
                            "raw_data": occurrence["raw_values"]})
    return {"payload_version": 1, "sources": sources, "debates": debates,
            "occurrences": occurrences,
            "expected_counts": {"sources": 4, "occurrences": 136, "linked_occurrences": 99,
                                "unlinked_occurrences": 37, "debates": 94}}


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--write", action="store_true", help="Enable remote transaction (requires reviewed importer setup)")
    args = parser.parse_args()
    report = json.loads(REPORT.read_text(encoding="utf-8"))
    result = transform(report)
    OUT.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    payload = build_rpc_payload(result, report)
    PAYLOAD_OUT.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(result["summary"], ensure_ascii=False))
    print(f"JSON: {OUT.relative_to(ROOT)}; incidencias: {len(result['review_issues'])}")
    print(f"RPC payload: {PAYLOAD_OUT.relative_to(ROOT)}; fuentes={len(payload['sources'])}; debates={len(payload['debates'])}; ocurrencias={len(payload['occurrences'])}; enlazadas={sum(o['canonical_key'] is not None for o in payload['occurrences'])}; sin debate={sum(o['canonical_key'] is None for o in payload['occurrences'])}")
    if args.write:
        print("Escritura bloqueada: se requiere implementar y revisar el importador transaccional del esquema remoto.", file=sys.stderr)
        return 2
    if not args.dry_run:
        print("Modo informativo: use --dry-run; sin --write no se conecta a Supabase.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
