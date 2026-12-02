#!/usr/bin/env python3
"""Read every registered Google Sheets source through the production reader.

This is intentionally a read-only structural check: the reader uses the
spreadsheets.readonly OAuth scope and performs only metadata and Values API GETs.
"""

from __future__ import annotations

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from staging.google_sheets_reader import (
    GoogleSheetsReader,
    SheetsReaderError,
    build_readonly_sheets_service,
    load_source_config,
)

SOURCE_CONFIG_PATHS = (
    ROOT / "staging" / "sources" / "entrenamientos-2024-i.v1.json",
    ROOT / "staging" / "sources" / "entrenamientos-intensivos-2024-i.v1.json",
    ROOT / "staging" / "sources" / "entrenamientos-2024-ii.v1.json",
    ROOT / "staging" / "sources" / "proceso-de-seleccion-2024-ii.v1.json",
)


def check_source(service: object, config_path: Path) -> bool:
    try:
        config = load_source_config(config_path)
        snapshot = GoogleSheetsReader(service, config).read_snapshot()
    except SheetsReaderError as error:
        print(f"[{config_path.name}] FAILED — {type(error).__name__}: {error}")
        return False

    print(f"[{config.source_id}] OK")
    print(f"  Worksheet: {config.worksheet_name} (GID {config.worksheet_gid})")
    print(f"  Records: {len(snapshot.rows)}")
    print(
        "  Structure: "
        f"complete={snapshot.complete}, headers={len(snapshot.headers)}/{config.width}, "
        f"render_option={snapshot.render_option}"
    )
    return True


def main() -> int:
    try:
        service = build_readonly_sheets_service()
    except SheetsReaderError as error:
        print(
            f"Could not initialize read-only Google Sheets client: {type(error).__name__}: {error}",
            file=sys.stderr,
        )
        return 1

    results = [check_source(service, path) for path in SOURCE_CONFIG_PATHS]
    succeeded = sum(results)
    print(f"\nReader validation summary: {succeeded}/{len(SOURCE_CONFIG_PATHS)} sources succeeded.")
    return 0 if succeeded == len(SOURCE_CONFIG_PATHS) else 1


if __name__ == "__main__":
    raise SystemExit(main())
