#!/usr/bin/env python3
"""Export read-only Google Sheets snapshots to local JSON files."""

from __future__ import annotations

import json
import os
from pathlib import Path
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from staging.google_sheets_reader import (  # noqa: E402
    GoogleSheetsReader,
    SheetsReaderError,
    build_readonly_sheets_service,
    load_source_config,
)


SOURCE_CONFIG_PATHS = (
    ROOT / "staging/sources/entrenamientos-2024-i.v1.json",
    ROOT / "staging/sources/entrenamientos-intensivos-2024-i.v1.json",
    ROOT / "staging/sources/entrenamientos-2024-ii.v1.json",
    ROOT / "staging/sources/proceso-de-seleccion-2024-ii.v1.json",
)
OUTPUT_DIR = ROOT / "staging/snapshots"


def serialize_snapshot(config, snapshot) -> dict[str, object]:
    return {
        "source_id": config.source_id,
        "spreadsheet_id": config.spreadsheet_id,
        "worksheet_name": config.worksheet_name,
        "worksheet_gid": config.worksheet_gid,
        "render_option": snapshot.render_option,
        "complete": snapshot.complete,
        "snapshot_hash": snapshot.snapshot_hash,
        "headers": list(snapshot.headers),
        "row_count": len(snapshot.rows),
        "rows": [
            {
                "source_row_number": row.source_row_number,
                "values": list(row.values),
                "content_hash": row.content_hash,
                "external_key": row.external_key,
            }
            for row in snapshot.rows
        ],
    }


def write_atomic(path: Path, payload: dict[str, object]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary_path: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", newline="\n", dir=path.parent,
            prefix=f".{path.name}.", suffix=".tmp", delete=False,
        ) as output:
            temporary_path = Path(output.name)
            json.dump(payload, output, ensure_ascii=False, indent=2)
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary_path, path)
    except Exception:
        if temporary_path is not None:
            temporary_path.unlink(missing_ok=True)
        raise


def main() -> int:
    try:
        service = build_readonly_sheets_service()
    except SheetsReaderError as error:
        print(f"Could not initialize read-only client: {type(error).__name__}: {error}", file=sys.stderr)
        return 1

    failures = 0
    for config_path in SOURCE_CONFIG_PATHS:
        try:
            config = load_source_config(config_path)
            snapshot = GoogleSheetsReader(service, config).read_snapshot()
            output_path = OUTPUT_DIR / f"{config.source_id}.json"
            write_atomic(output_path, serialize_snapshot(config, snapshot))
            print(
                f"OK {output_path.relative_to(ROOT)}: {len(snapshot.rows)} rows; "
                f"complete={snapshot.complete}; hash={snapshot.snapshot_hash}"
            )
        except Exception as error:
            failures += 1
            print(f"FAILED {config_path.name}: {type(error).__name__}: {error}", file=sys.stderr)

    print(f"Exported {len(SOURCE_CONFIG_PATHS) - failures}/{len(SOURCE_CONFIG_PATHS)} sources.")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
