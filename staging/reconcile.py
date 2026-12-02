"""Pure capture validation and conservative Google Sheets row reconciliation.

This module performs no network, filesystem, database, or SQL operations. Content
matches and identity associations are separate results; row numbers are locators,
never durable identities.
"""

from __future__ import annotations

from collections import Counter, defaultdict
from collections.abc import Sequence as ABCSequence
from dataclasses import dataclass
from enum import Enum
import hashlib
import json
from typing import Iterable, Mapping, Sequence


SUPPORTED_RENDER_OPTIONS = frozenset({"FORMATTED_VALUE"})
HASH_SCHEMA = "debate-library-sheet-row-v1"


class SnapshotError(ValueError):
    """Base class for invalid snapshots or row data."""


class HeaderMismatchError(SnapshotError):
    """Headers are not the configured, valid, ordered schema."""

    def __init__(self, report: "HeaderReport") -> None:
        self.report = report
        super().__init__(report.describe())


class IncompleteSnapshotError(SnapshotError):
    """The reader cannot guarantee that this is a complete worksheet snapshot."""


class RowWidthError(SnapshotError):
    """Raised instead of truncating a row wider than the configured schema."""


class RenderOptionError(SnapshotError):
    """The requested rendering mode is not supported by this capture schema."""


class SnapshotIntegrityError(SnapshotError):
    """A manually supplied snapshot or row violates the validated data contract."""


class HashContentMismatchError(SnapshotIntegrityError):
    """Rows share a digest but their canonical serialized content differs."""


@dataclass(frozen=True)
class HeaderReport:
    observed_count: int
    expected_count: int | None
    empty_positions: tuple[int, ...] = ()
    repeated_values: tuple[str, ...] = ()
    added_values: tuple[str, ...] = ()
    removed_values: tuple[str, ...] = ()
    reordered: bool = False
    count_mismatch: bool = False

    @property
    def valid(self) -> bool:
        return not (
            self.empty_positions
            or self.repeated_values
            or self.added_values
            or self.removed_values
            or self.reordered
            or self.count_mismatch
        )

    def describe(self) -> str:
        details: list[str] = []
        if self.count_mismatch:
            details.append(
                f"expected {self.expected_count} headers, observed {self.observed_count}"
            )
        if self.empty_positions:
            details.append(f"empty headers at positions {self.empty_positions}")
        if self.repeated_values:
            details.append(f"repeated headers {self.repeated_values!r}")
        if self.added_values:
            details.append(f"unexpected/additional headers {self.added_values!r}")
        if self.removed_values:
            details.append(f"missing headers {self.removed_values!r}")
        if self.reordered:
            details.append("headers have the same values but a different order")
        return "; ".join(details) or "headers match"


def inspect_headers(
    observed: Sequence[object],
    expected: Sequence[str] | None = None,
    *,
    expected_width: int | None = None,
) -> HeaderReport:
    """Describe header problems without normalizing, renaming, or correcting them."""
    if not isinstance(observed, ABCSequence) or isinstance(observed, (str, bytes)):
        raise SnapshotError("Observed headers must be a sequence of strings")
    if expected is not None and (
        not isinstance(expected, ABCSequence) or isinstance(expected, (str, bytes))
    ):
        raise SnapshotError("Configured headers must be a sequence of strings")
    if expected_width is not None and (
        not isinstance(expected_width, int)
        or isinstance(expected_width, bool)
        or expected_width < 1
    ):
        raise SnapshotError("Expected header width must be a positive integer")
    if any(not isinstance(value, str) for value in observed):
        raise SnapshotError("Header cells must be strings")
    observed_tuple = tuple(observed)
    expected_tuple = tuple(expected) if expected is not None else None
    if expected_tuple is not None and any(not isinstance(value, str) for value in expected_tuple):
        raise SnapshotError("Configured header cells must be strings")

    observed_counts = Counter(observed_tuple)
    repeated = tuple(sorted(value for value, count in observed_counts.items() if count > 1))
    empty = tuple(index for index, value in enumerate(observed_tuple, start=1) if value == "")

    added: tuple[str, ...] = ()
    removed: tuple[str, ...] = ()
    reordered = False
    target_width = expected_width
    if expected_tuple is not None:
        if target_width is None:
            target_width = len(expected_tuple)
        expected_counts = Counter(expected_tuple)
        added_counts = observed_counts - expected_counts
        removed_counts = expected_counts - observed_counts
        added = tuple(value for value in observed_tuple if added_counts[value] > 0)
        # Emit each surplus occurrence once, in expected-schema order.
        remaining = added_counts.copy()
        added_list: list[str] = []
        for value in observed_tuple:
            if remaining[value] > 0:
                added_list.append(value)
                remaining[value] -= 1
        added = tuple(added_list)
        remaining = removed_counts.copy()
        removed_list: list[str] = []
        for value in expected_tuple:
            if remaining[value] > 0:
                removed_list.append(value)
                remaining[value] -= 1
        removed = tuple(removed_list)
        reordered = (
            observed_tuple != expected_tuple
            and not added
            and not removed
            and len(observed_tuple) == len(expected_tuple)
        )
    count_mismatch = target_width is not None and len(observed_tuple) != target_width

    return HeaderReport(
        observed_count=len(observed_tuple),
        expected_count=target_width,
        empty_positions=empty,
        repeated_values=repeated,
        added_values=added,
        removed_values=removed,
        reordered=reordered,
        count_mismatch=count_mismatch,
    )


def _validate_headers(
    headers: Sequence[object],
    expected: Sequence[str],
    *,
    expected_width: int | None = None,
) -> tuple[str, ...]:
    if not isinstance(expected, ABCSequence) or isinstance(expected, (str, bytes)):
        raise SnapshotIntegrityError("Expected headers must be a sequence of strings")
    if not isinstance(headers, ABCSequence) or isinstance(headers, (str, bytes)):
        raise SnapshotIntegrityError("Observed headers must be a sequence of strings")
    configured = tuple(expected)
    width = len(configured) if expected_width is None else expected_width
    if not isinstance(width, int) or isinstance(width, bool) or width < 1:
        raise SnapshotIntegrityError("Expected schema width must be a positive integer")
    configured_report = inspect_headers(
        configured, expected=configured, expected_width=width
    )
    if not configured_report.valid:
        raise HeaderMismatchError(configured_report)
    observed = tuple(headers)
    report = inspect_headers(observed, expected=configured, expected_width=width)
    if not report.valid:
        raise HeaderMismatchError(report)
    return observed


def _validate_render_option(render_option: str) -> None:
    if not isinstance(render_option, str) or render_option not in SUPPORTED_RENDER_OPTIONS:
        raise RenderOptionError(
            f"Unsupported render option {render_option!r}; supported: "
            f"{sorted(SUPPORTED_RENDER_OPTIONS)!r}"
        )


def _validate_cells(values: Sequence[object], *, expected_width: int | None = None) -> tuple[str, ...]:
    if not isinstance(values, ABCSequence) or isinstance(values, (str, bytes)):
        raise SnapshotIntegrityError("Row values must be a sequence of strings")
    if any(not isinstance(value, str) for value in values):
        invalid = next(value for value in values if not isinstance(value, str))
        raise SnapshotIntegrityError(
            "FORMATTED_VALUE cells must be strings; "
            f"received {type(invalid).__name__}. Use \"\" for an empty cell; None is rejected."
        )
    result = tuple(values)
    if expected_width is not None and len(result) != expected_width:
        raise SnapshotIntegrityError(
            f"Expected {expected_width} cell strings, received {len(result)}"
        )
    return result


def serialize_row(
    headers: Sequence[str], values: Sequence[str], *, render_option: str
) -> bytes:
    """Canonical UTF-8 JSON bytes for one row and its schema/render contract.

    Keys are sorted and JSON is compact with literal Unicode. Header order and the
    exact string values are retained. Empty cells are represented only as ``""``;
    ``None`` and non-string values are rejected rather than coerced.
    """
    _validate_render_option(render_option)
    header_tuple = _validate_headers(headers, headers)
    values_tuple = _validate_cells(values, expected_width=len(header_tuple))
    payload = {
        "schema": HASH_SCHEMA,
        "render_option": render_option,
        "headers": list(header_tuple),
        "values": list(values_tuple),
    }
    return json.dumps(
        payload,
        ensure_ascii=False,
        separators=(",", ":"),
        sort_keys=True,
        allow_nan=False,
    ).encode("utf-8")


def hash_row(
    headers: Sequence[str], values: Sequence[str], *, render_option: str
) -> str:
    return hashlib.sha256(
        serialize_row(headers, values, render_option=render_option)
    ).hexdigest()


@dataclass(frozen=True)
class CapturedRow:
    source_row_number: int
    values: tuple[str, ...]
    content_hash: str
    external_key: str | None = None


@dataclass(frozen=True)
class Snapshot:
    headers: tuple[str, ...]
    rows: tuple[CapturedRow, ...]
    render_option: str
    complete: bool

    def __post_init__(self) -> None:
        if self.complete is not True:
            raise IncompleteSnapshotError("Snapshot is incomplete; reconciliation is unsafe")
        if not isinstance(self.headers, tuple) or not isinstance(self.rows, tuple):
            raise SnapshotIntegrityError("Snapshot headers and rows must be immutable tuples")
        _validate_render_option(self.render_option)
        valid_headers = _validate_headers(self.headers, self.headers)
        seen_numbers: set[int] = set()
        seen_keys: set[str] = set()
        for row in self.rows:
            if not isinstance(row, CapturedRow):
                raise SnapshotIntegrityError("Snapshot rows must be CapturedRow instances")
            if not isinstance(row.values, tuple):
                raise SnapshotIntegrityError("Captured row values must be an immutable tuple")
            if (
                not isinstance(row.source_row_number, int)
                or isinstance(row.source_row_number, bool)
                or row.source_row_number < 1
            ):
                raise SnapshotIntegrityError("Source row numbers must be positive integers")
            if row.source_row_number in seen_numbers:
                raise SnapshotIntegrityError("Source row numbers must be unique within a snapshot")
            seen_numbers.add(row.source_row_number)
            values = _validate_cells(row.values, expected_width=len(valid_headers))
            if all(value == "" for value in values):
                raise SnapshotIntegrityError("Completely empty rows must not be stored in a Snapshot")
            if row.external_key is not None and (
                not isinstance(row.external_key, str) or not row.external_key
            ):
                raise SnapshotIntegrityError("external_key must be a non-empty string or None")
            if row.external_key is not None and row.external_key in seen_keys:
                raise SnapshotIntegrityError("external_key values must be unique within a snapshot")
            if row.external_key is not None:
                seen_keys.add(row.external_key)
            expected_hash = hash_row(valid_headers, values, render_option=self.render_option)
            if row.content_hash != expected_hash:
                raise SnapshotIntegrityError(
                    f"Content hash does not match serialized values at source row {row.source_row_number}"
                )

    @property
    def snapshot_hash(self) -> str:
        """Hash of ordered row contents plus schema and validated render option."""
        payload = {
            "schema": HASH_SCHEMA,
            "render_option": self.render_option,
            "headers": list(self.headers),
            "rows": [list(row.values) for row in self.rows],
        }
        raw = json.dumps(
            payload,
            ensure_ascii=False,
            separators=(",", ":"),
            sort_keys=True,
            allow_nan=False,
        ).encode("utf-8")
        return hashlib.sha256(raw).hexdigest()


def capture_snapshot(
    headers: Sequence[object],
    rows: Iterable[Sequence[object]],
    *,
    expected_headers: Sequence[str],
    expected_width: int | None = None,
    complete: bool,
    render_option: str,
    first_data_row_number: int = 2,
    row_external_keys: Mapping[int, str] | None = None,
) -> Snapshot:
    """Validate a complete response and pad rows to the configured width.

    Google Sheets ``FORMATTED_VALUE`` returns cell values as strings. Missing
    trailing API cells are padded with ``""``; explicit ``None`` is rejected to
    avoid silently equating null with an empty string. ``complete`` must be
    established by the reader; this function cannot infer a truncated response.
    """
    if complete is not True:
        raise IncompleteSnapshotError("Snapshot is incomplete; reconciliation is unsafe")
    _validate_render_option(render_option)
    observed = _validate_headers(
        headers, expected_headers, expected_width=expected_width
    )
    width = len(observed)
    if (
        not isinstance(first_data_row_number, int)
        or isinstance(first_data_row_number, bool)
        or first_data_row_number < 1
    ):
        raise SnapshotIntegrityError("first_data_row_number must be a positive integer")

    captured: list[CapturedRow] = []
    keys = row_external_keys or {}
    try:
        row_iterator = iter(rows)
    except TypeError as error:
        raise SnapshotIntegrityError("Rows must be an iterable of row sequences") from error
    for offset, raw_row in enumerate(row_iterator):
        row_number = first_data_row_number + offset
        raw_values = _validate_cells(raw_row)
        if len(raw_values) > width:
            raise RowWidthError(
                f"Source row {row_number} has {len(raw_values)} values; configured width is {width}"
            )
        values = raw_values + ("",) * (width - len(raw_values))
        if all(value == "" for value in values):
            continue
        captured.append(
            CapturedRow(
                source_row_number=row_number,
                values=values,
                content_hash=hash_row(observed, values, render_option=render_option),
                external_key=keys.get(row_number),
            )
        )
    return Snapshot(
        headers=observed,
        rows=tuple(captured),
        render_option=render_option,
        complete=complete,
    )


class ChangeKind(str, Enum):
    NEW = "new"
    UNCHANGED = "unchanged"
    MODIFIED_CANDIDATE = "modified_candidate"
    MISSING = "missing"
    REAPPEARED = "reappeared"
    AMBIGUOUS = "ambiguous"


@dataclass(frozen=True)
class KnownMissingOccurrence:
    external_key: str
    row: CapturedRow


@dataclass(frozen=True)
class ContentMatch:
    """Verified content grouping; it does not imply identity assignment."""

    content_hash: str
    previous_rows: tuple[int, ...]
    current_rows: tuple[int, ...]
    previous_count: int
    current_count: int
    multiplicity_delta: int
    serialized_content_verified: bool


@dataclass(frozen=True)
class IdentityAssociation:
    external_key: str
    previous_row: int
    current_row: int
    evidence: str


@dataclass(frozen=True)
class Change:
    kind: ChangeKind
    previous_rows: tuple[int, ...] = ()
    current_rows: tuple[int, ...] = ()
    # Populated only for identity associations proven unique and exact.
    external_keys: tuple[str, ...] = ()
    # Review hints are explicitly not assignments or authorization to transfer.
    possible_previous_keys: tuple[str, ...] = ()
    evidence: str = ""
    requires_review: bool = False
    versions_to_create: int = 0
    old_occurrences_become_missing: bool = False
    previous_count: int = 0
    current_count: int = 0
    multiplicity_delta: int = 0


@dataclass(frozen=True)
class Reconciliation:
    changes: tuple[Change, ...]
    content_matches: tuple[ContentMatch, ...] = ()
    identity_associations: tuple[IdentityAssociation, ...] = ()

    @property
    def versions_to_create(self) -> int:
        return sum(change.versions_to_create for change in self.changes)

    def of_kind(self, kind: ChangeKind) -> tuple[Change, ...]:
        return tuple(change for change in self.changes if change.kind == kind)


def _serialized(row: CapturedRow, headers: Sequence[str], render_option: str) -> bytes:
    return serialize_row(headers, row.values, render_option=render_option)


def _verify_group(
    rows: Sequence[CapturedRow], headers: Sequence[str], render_option: str
) -> bytes:
    if not rows:
        raise SnapshotIntegrityError("Cannot verify an empty content group")
    serialized = _serialized(rows[0], headers, render_option)
    for row in rows:
        if hash_row(headers, row.values, render_option=render_option) != row.content_hash:
            raise SnapshotIntegrityError(
                f"Content hash mismatch at source row {row.source_row_number}"
            )
        if _serialized(row, headers, render_option) != serialized:
            raise HashContentMismatchError(
                "Rows share a hash grouping but have different serialized contents"
            )
    return serialized


def reconcile_snapshots(
    previous: Snapshot | None,
    current: Snapshot,
    *,
    known_missing: Sequence[KnownMissingOccurrence] = (),
) -> Reconciliation:
    """Compare snapshots while separating equal content from proven identity.

    A unique exact row can preserve its external key. Any content group with at
    least two occurrences on either side is identity-ambiguous: multiplicity is
    reported, but no individual key is assigned by row number or ordinal. A unique
    same-position replacement is only a review-required modification candidate
    and never inherits the old key.
    """
    if not isinstance(current, Snapshot):
        raise SnapshotIntegrityError("current must be a validated Snapshot")
    if previous is not None and not isinstance(previous, Snapshot):
        raise SnapshotIntegrityError("previous must be a validated Snapshot or None")
    if not isinstance(known_missing, ABCSequence):
        raise SnapshotIntegrityError("known_missing must be a sequence")
    if any(not isinstance(item, KnownMissingOccurrence) for item in known_missing):
        raise SnapshotIntegrityError("known_missing items must be KnownMissingOccurrence instances")
    if previous is not None:
        if previous.headers != current.headers:
            raise HeaderMismatchError(inspect_headers(current.headers, previous.headers))
        if previous.render_option != current.render_option:
            raise RenderOptionError("Snapshots use incompatible render options")
    if any(row.external_key is not None for row in current.rows):
        raise SnapshotIntegrityError(
            "Current observations must not carry external keys; only prior persisted "
            "occurrences may provide identity evidence"
        )

    output: list[Change] = []
    content_matches: list[ContentMatch] = []
    associations: list[IdentityAssociation] = []

    old_by_hash: dict[str, list[CapturedRow]] = defaultdict(list)
    new_by_hash: dict[str, list[CapturedRow]] = defaultdict(list)
    missing_by_hash: dict[str, list[KnownMissingOccurrence]] = defaultdict(list)
    previous_keys: set[str] = set()
    for row in previous.rows if previous else ():
        old_by_hash[row.content_hash].append(row)
        if row.external_key is not None:
            previous_keys.add(row.external_key)
    for row in current.rows:
        new_by_hash[row.content_hash].append(row)
    missing_keys: set[str] = set()
    for item in known_missing:
        if not isinstance(item.row, CapturedRow):
            raise SnapshotIntegrityError("Known missing occurrence requires a valid CapturedRow")
        if not isinstance(item.external_key, str) or not item.external_key:
            raise SnapshotIntegrityError("Known missing occurrence requires an external_key")
        if item.external_key in previous_keys:
            raise SnapshotIntegrityError(
                "An external_key cannot be both active in previous and listed as known missing"
            )
        if item.external_key in missing_keys:
            raise SnapshotIntegrityError("Known-missing external keys must be unique")
        missing_keys.add(item.external_key)
        if item.row.external_key is not None and item.row.external_key != item.external_key:
            raise SnapshotIntegrityError("Known-missing key does not match its stored row identity")
        # Validate historical data under the current schema/render contract before
        # considering its hash as reappearance evidence.
        expected_hash = hash_row(current.headers, item.row.values, render_option=current.render_option)
        if expected_hash != item.row.content_hash:
            raise SnapshotIntegrityError("Known missing occurrence has an invalid content hash")
        missing_by_hash[item.row.content_hash].append(item)

    old_hashes = set(old_by_hash)
    new_hashes = set(new_by_hash)
    matched_hashes = old_hashes & new_hashes
    consumed_old: set[int] = set()
    consumed_new: set[int] = set()

    # Shared hashes are candidates only. Verify serialized bytes on both sides
    # before reporting content equality or making any unique association.
    for content_hash in sorted(matched_hashes):
        olds = old_by_hash[content_hash]
        news = new_by_hash[content_hash]
        historical_missing = missing_by_hash.get(content_hash, [])
        old_payload = _verify_group(olds, current.headers, current.render_option)
        new_payload = _verify_group(news, current.headers, current.render_option)
        if old_payload != new_payload:
            raise HashContentMismatchError(
                f"Hash {content_hash} groups different serialized contents across snapshots"
            )
        if historical_missing:
            missing_payload = _verify_group(
                [item.row for item in historical_missing],
                current.headers,
                current.render_option,
            )
            if old_payload != missing_payload:
                raise HashContentMismatchError(
                    f"Hash {content_hash} conflicts with stored missing-row content"
                )
        prior_count = len(olds) + len(historical_missing)
        prior_rows = [row.source_row_number for row in olds] + [
            item.row.source_row_number for item in historical_missing
        ]
        content_matches.append(
            ContentMatch(
                content_hash=content_hash,
                previous_rows=tuple(sorted(prior_rows)),
                current_rows=tuple(sorted(row.source_row_number for row in news)),
                previous_count=prior_count,
                current_count=len(news),
                multiplicity_delta=len(news) - prior_count,
                serialized_content_verified=True,
            )
        )
        consumed_old.update(id(row) for row in olds)
        consumed_new.update(id(row) for row in news)
        if len(olds) == len(news) == 1 and not historical_missing:
            old, new = olds[0], news[0]
            if old.external_key:
                associations.append(
                    IdentityAssociation(
                        external_key=old.external_key,
                        previous_row=old.source_row_number,
                        current_row=new.source_row_number,
                        evidence="unique SHA-256 candidate plus equal canonical serialized content",
                    )
                )
            output.append(
                Change(
                    ChangeKind.UNCHANGED,
                    previous_rows=(old.source_row_number,),
                    current_rows=(new.source_row_number,),
                    external_keys=(old.external_key,) if old.external_key else (),
                    evidence="unique exact content match; identity retained only when prior key exists",
                    previous_count=1,
                    current_count=1,
                )
            )
        else:
            keys = tuple(sorted(
                [row.external_key for row in olds if row.external_key]
                + [item.external_key for item in historical_missing]
            ))
            delta = len(news) - prior_count
            output.append(
                Change(
                    ChangeKind.AMBIGUOUS,
                    previous_rows=tuple(sorted(prior_rows)),
                    current_rows=tuple(sorted(row.source_row_number for row in news)),
                    possible_previous_keys=keys,
                    evidence=(
                        "content multiplicity is known, but individual duplicate identities "
                        "cannot be assigned by position or ordinal"
                    ),
                    requires_review=True,
                    versions_to_create=max(delta, 0),
                    # Individual duplicate presence cannot be assigned safely.
                    old_occurrences_become_missing=False,
                    previous_count=prior_count,
                    current_count=len(news),
                    multiplicity_delta=delta,
                )
            )

    # Unique reappearance is safe only when exactly one current occurrence and
    # one historical missing identity have verified identical serialized bytes.
    remaining_new_hashes = new_hashes - matched_hashes
    new_only_rows: list[CapturedRow] = []
    for content_hash in sorted(remaining_new_hashes):
        news = new_by_hash[content_hash]
        _verify_group(news, current.headers, current.render_option)
        missing = missing_by_hash.get(content_hash, [])
        if missing:
            missing_rows = [item.row for item in missing]
            missing_payload = _verify_group(
                missing_rows, current.headers, current.render_option
            )
            current_payload = _verify_group(news, current.headers, current.render_option)
            if missing_payload != current_payload:
                raise HashContentMismatchError(
                    "Known-missing and current rows share a hash but differ in serialized content"
                )
            content_matches.append(
                ContentMatch(
                    content_hash=content_hash,
                    previous_rows=tuple(
                        sorted(item.row.source_row_number for item in missing)
                    ),
                    current_rows=tuple(sorted(row.source_row_number for row in news)),
                    previous_count=len(missing),
                    current_count=len(news),
                    multiplicity_delta=len(news) - len(missing),
                    serialized_content_verified=True,
                )
            )
        if len(news) == 1 and len(missing) == 1:
            new = news[0]
            old = missing[0].row
            if _serialized(old, current.headers, current.render_option) != _serialized(
                new, current.headers, current.render_option
            ):
                raise HashContentMismatchError(
                    "Reappearance hash matched but serialized content differed"
                )
            consumed_new.add(id(new))
            associations.append(
                IdentityAssociation(
                    external_key=missing[0].external_key,
                    previous_row=old.source_row_number,
                    current_row=new.source_row_number,
                    evidence="unique exact match to one known missing occurrence",
                )
            )
            output.append(
                Change(
                    ChangeKind.REAPPEARED,
                    previous_rows=(old.source_row_number,),
                    current_rows=(new.source_row_number,),
                    external_keys=(missing[0].external_key,),
                    evidence="unique hash and serialized-content match to known missing identity",
                    previous_count=1,
                    current_count=1,
                )
            )
        elif missing:
            consumed_new.update(id(row) for row in news)
            missing_keys = tuple(sorted(item.external_key for item in missing))
            delta = len(news) - len(missing)
            output.append(
                Change(
                    ChangeKind.AMBIGUOUS,
                    previous_rows=tuple(
                        sorted(item.row.source_row_number for item in missing)
                    ),
                    current_rows=tuple(sorted(row.source_row_number for row in news)),
                    possible_previous_keys=missing_keys,
                    evidence=(
                        "reappearance content matches one or more missing occurrences, "
                        "but individual identities cannot be resolved"
                    ),
                    requires_review=True,
                    versions_to_create=max(delta, 0),
                    previous_count=len(missing),
                    current_count=len(news),
                    multiplicity_delta=delta,
                )
            )
        elif len(news) > 1:
            # A first-seen duplicate group has a known count, but row order does
            # not establish a durable identity for any individual copy.
            output.append(
                Change(
                    ChangeKind.AMBIGUOUS,
                    current_rows=tuple(sorted(row.source_row_number for row in news)),
                    evidence="multiple first-seen copies share identical content; preserve count, review identity assignment",
                    requires_review=True,
                    versions_to_create=len(news),
                    current_count=len(news),
                    multiplicity_delta=len(news),
                )
            )
        else:
            new_only_rows.extend(news)

    # Groups present only in the previous snapshot. Duplicate identities remain
    # ambiguous even when their entire content group disappears.
    old_only_rows: list[CapturedRow] = []
    for content_hash in sorted(old_hashes - new_hashes):
        olds = old_by_hash[content_hash]
        _verify_group(olds, current.headers, current.render_option)
        consumed_old.update(id(row) for row in olds)
        if len(olds) == 1:
            old = olds[0]
            old_only_rows.append(old)
            output.append(
                Change(
                    ChangeKind.MISSING,
                    previous_rows=(old.source_row_number,),
                    external_keys=(old.external_key,) if old.external_key else (),
                    evidence="unique prior content absent from the complete current snapshot",
                    previous_count=1,
                    multiplicity_delta=-1,
                )
            )
        else:
            output.append(
                Change(
                    ChangeKind.AMBIGUOUS,
                    previous_rows=tuple(sorted(row.source_row_number for row in olds)),
                    possible_previous_keys=tuple(
                        sorted(row.external_key for row in olds if row.external_key)
                    ),
                    evidence="all copies of a duplicate content group disappeared; preserve identities for review",
                    requires_review=True,
                    old_occurrences_become_missing=True,
                    previous_count=len(olds),
                    current_count=0,
                    multiplicity_delta=-len(olds),
                )
            )

    # Remaining one-to-one positional candidates are possible edits only. They
    # receive no identity association and must be reviewed before any key reuse.
    if (
        len(old_only_rows) == 1
        and len(new_only_rows) == 1
        and old_only_rows[0].source_row_number == new_only_rows[0].source_row_number
    ):
        old, new = old_only_rows[0], new_only_rows[0]
        # Replace the single missing/new entries emitted above with one candidate.
        output = [
            change
            for change in output
            if not (
                change.kind in (ChangeKind.MISSING, ChangeKind.NEW)
                and change.previous_rows == (old.source_row_number,)
                or change.kind == ChangeKind.NEW
                and change.current_rows == (new.source_row_number,)
            )
        ]
        output.append(
            Change(
                ChangeKind.MODIFIED_CANDIDATE,
                previous_rows=(old.source_row_number,),
                current_rows=(new.source_row_number,),
                possible_previous_keys=(old.external_key,) if old.external_key else (),
                evidence="unique same-row replacement candidate; row number is not identity proof",
                requires_review=True,
                versions_to_create=1,
                old_occurrences_become_missing=True,
                previous_count=1,
                current_count=1,
            )
        )
    elif old_only_rows and new_only_rows:
        # Multiple edits/moves/deletions/insertions cannot be paired safely.
        output = [
            change
            for change in output
            if not (
                change.kind == ChangeKind.MISSING
                and change.previous_rows in {(row.source_row_number,) for row in old_only_rows}
                or change.kind == ChangeKind.NEW
                and change.current_rows in {(row.source_row_number,) for row in new_only_rows}
            )
        ]
        output.append(
            Change(
                ChangeKind.AMBIGUOUS,
                previous_rows=tuple(sorted(row.source_row_number for row in old_only_rows)),
                current_rows=tuple(sorted(row.source_row_number for row in new_only_rows)),
                possible_previous_keys=tuple(
                    sorted(row.external_key for row in old_only_rows if row.external_key)
                ),
                evidence="unmatched rows may be edits, moves, or independent insertions/deletions",
                requires_review=True,
                versions_to_create=len(new_only_rows),
                old_occurrences_become_missing=True,
                previous_count=len(old_only_rows),
                current_count=len(new_only_rows),
                multiplicity_delta=len(new_only_rows) - len(old_only_rows),
            )
        )
    else:
        for row in new_only_rows:
            output.append(
                Change(
                    ChangeKind.NEW,
                    current_rows=(row.source_row_number,),
                    evidence="new exact content occurrence with no matching missing identity",
                    versions_to_create=1,
                    current_count=1,
                    multiplicity_delta=1,
                )
            )

    priority = {
        ChangeKind.UNCHANGED: 0,
        ChangeKind.REAPPEARED: 1,
        ChangeKind.MODIFIED_CANDIDATE: 2,
        ChangeKind.NEW: 3,
        ChangeKind.MISSING: 4,
        ChangeKind.AMBIGUOUS: 5,
    }
    output.sort(
        key=lambda item: (
            min(item.current_rows or item.previous_rows or (0,)),
            priority[item.kind],
            item.previous_rows,
            item.current_rows,
        )
    )
    return Reconciliation(
        changes=tuple(output),
        content_matches=tuple(
            sorted(content_matches, key=lambda item: (item.previous_rows, item.current_rows))
        ),
        identity_associations=tuple(
            sorted(
                associations,
                key=lambda item: (item.current_row, item.previous_row, item.external_key),
            )
        ),
    )
