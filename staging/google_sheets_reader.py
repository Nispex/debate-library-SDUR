"""Read-only Google Sheets reader that produces reconciler Snapshots."""

from __future__ import annotations

from dataclasses import dataclass
from collections.abc import Sequence as ABCSequence
import json
from pathlib import Path
import re
from typing import Any, Mapping, Sequence
from urllib.parse import quote

import requests
from google.auth.exceptions import GoogleAuthError, TransportError

from .reconcile import (
    SUPPORTED_RENDER_OPTIONS,
    Snapshot,
    SnapshotError,
    capture_snapshot,
)


GOOGLE_SHEETS_READONLY_SCOPE = "https://www.googleapis.com/auth/spreadsheets.readonly"
REQUEST_TIMEOUT = (5, 30)  # connect timeout, response/read timeout in seconds
GOOGLE_SHEETS_API_BASE = "https://sheets.googleapis.com/v4/spreadsheets"
DEFAULT_CREDENTIALS_PATH = (
    Path(__file__).resolve().parents[1]
    / "credentials"
    / "google-service-account.json"
)


class SheetsReaderError(RuntimeError):
    """Base class for configuration, API, or response errors."""


class SheetsAuthenticationError(SheetsReaderError):
    """The local read-only Sheets client could not be initialized."""


class SheetsReadError(SheetsReaderError):
    """A metadata or values API request failed."""


class SheetsHTTPError(SheetsReadError):
    """Google Sheets returned a non-success HTTP status."""


class SheetsTimeoutError(SheetsReadError):
    """A metadata or values request exceeded its configured timeout."""


class InvalidSheetsResponseError(SheetsReaderError):
    """The API returned a response that does not match the expected shape/range."""


class IncompleteSheetsResponseError(SheetsReaderError):
    """The API response is empty, truncated, or explicitly incomplete."""


class WorksheetNotFoundError(SheetsReaderError):
    """The configured numeric GID is not present in spreadsheet metadata."""


class WorksheetNameMismatchError(SheetsReaderError):
    """The configured GID exists, but its title differs from the source config."""


@dataclass(frozen=True)
class SheetSourceConfig:
    schema_version: int
    source_id: str
    spreadsheet_id: str
    worksheet_gid: int
    worksheet_name: str
    render_option: str
    width: int
    headers: tuple[str, ...]

    def __post_init__(self) -> None:
        """Validate every instance, including direct construction.

        `from_mapping` only adapts the JSON array to an immutable tuple; keeping
        validation here prevents callers from bypassing it with the dataclass API.
        """
        if not isinstance(self.schema_version, int) or isinstance(self.schema_version, bool):
            raise SheetsReaderError("schema_version must be an integer")
        if self.schema_version < 1:
            raise SheetsReaderError("schema_version must be a positive integer")
        for name in ("source_id", "spreadsheet_id", "worksheet_name"):
            value = getattr(self, name)
            if not isinstance(value, str) or not value.strip():
                raise SheetsReaderError(f"{name} must be a non-empty string")
        if (
            not isinstance(self.worksheet_gid, int)
            or isinstance(self.worksheet_gid, bool)
            or self.worksheet_gid < 1
        ):
            raise SheetsReaderError("worksheet_gid must be a positive integer")
        if not isinstance(self.width, int) or isinstance(self.width, bool) or self.width < 1:
            raise SheetsReaderError("width must be a positive integer")
        if not isinstance(self.headers, tuple):
            raise SheetsReaderError("headers must be an immutable tuple of strings")
        if any(not isinstance(header, str) for header in self.headers):
            raise SheetsReaderError("Configured headers must all be strings")
        if len(self.headers) != self.width:
            raise SheetsReaderError(
                f"Configured width {self.width} does not match {len(self.headers)} headers"
            )
        if any(header == "" for header in self.headers):
            raise SheetsReaderError("Configured headers must not be empty")
        if len(set(self.headers)) != len(self.headers):
            raise SheetsReaderError("Configured headers must not contain duplicates")
        if (
            not isinstance(self.render_option, str)
            or self.render_option not in SUPPORTED_RENDER_OPTIONS
        ):
            raise SheetsReaderError(f"Unsupported render option: {self.render_option!r}")

    @classmethod
    def from_mapping(cls, data: Mapping[str, Any]) -> "SheetSourceConfig":
        if not isinstance(data, Mapping):
            raise SheetsReaderError("Source configuration root must be an object")
        try:
            headers = data["headers"]
            if not isinstance(headers, ABCSequence) or isinstance(headers, (str, bytes)):
                raise SheetsReaderError("headers must be a collection of strings")
            return cls(
                schema_version=data["schema_version"],
                source_id=data["source_id"],
                spreadsheet_id=data["spreadsheet_id"],
                worksheet_gid=data["worksheet_gid"],
                worksheet_name=data["worksheet_name"],
                render_option=data["render_option"],
                width=data["width"],
                headers=tuple(headers),
            )
        except (KeyError, TypeError) as error:
            raise SheetsReaderError(f"Invalid source configuration: {error}") from error


def load_source_config(path: str | Path) -> SheetSourceConfig:
    """Load a versioned JSON source config without connecting to Google."""
    try:
        with Path(path).open("r", encoding="utf-8") as file:
            data = json.load(file)
    except (OSError, json.JSONDecodeError) as error:
        raise SheetsReaderError(f"Could not load source configuration: {error}") from error
    if not isinstance(data, dict):
        raise SheetsReaderError("Source configuration root must be a JSON object")
    return SheetSourceConfig.from_mapping(data)


def build_readonly_sheets_service(
    credentials_path: str | Path = DEFAULT_CREDENTIALS_PATH,
) -> Any:
    """Build a Requests session using read-only service-account JWT access."""
    try:
        from google.oauth2 import service_account
        from google.auth.transport.requests import AuthorizedSession

        credentials = service_account.Credentials.from_service_account_file(
            str(credentials_path), scopes=[GOOGLE_SHEETS_READONLY_SCOPE]
        )
        credentials = credentials.with_always_use_jwt_access(True)
        return AuthorizedSession(credentials)
    except Exception as error:
        raise SheetsAuthenticationError(
            f"Could not initialize read-only Google Sheets authentication: {type(error).__name__}"
        ) from error


def _quote_sheet_title(title: str) -> str:
    return "'" + title.replace("'", "''") + "'"


def _validate_response_range(
    response_range: object, worksheet_name: str, width: int
) -> None:
    if not isinstance(response_range, str) or "!" not in response_range:
        raise InvalidSheetsResponseError("Values response is missing a valid range")
    sheet_part, cell_range = response_range.split("!", 1)
    if sheet_part.startswith("'") and sheet_part.endswith("'"):
        sheet_part = sheet_part[1:-1].replace("''", "'")
    if sheet_part != worksheet_name:
        raise InvalidSheetsResponseError(
            "Values response range refers to a different worksheet"
        )
    # The values response may report a varying last row, but its range must begin
    # exactly at A1 and extend through the configured last column.
    match = re.fullmatch(r"A1:([A-Z]+)([1-9][0-9]*)?", cell_range)
    if not match:
        raise InvalidSheetsResponseError(
            "Values response range must begin exactly at A1 and use a positive decimal end row"
        )
    end_column = match.group(1)
    if _column_number(end_column) != width:
        raise IncompleteSheetsResponseError(
            "Values response range does not cover the configured worksheet width"
        )


def _column_number(column: str) -> int:
    number = 0
    for char in column:
        number = number * 26 + ord(char) - ord("A") + 1
    return number


def _request_json(
    session: Any,
    url: str,
    *,
    params: Mapping[str, str],
    stage: str,
) -> Mapping[str, Any]:
    """Perform one authenticated GET and validate its HTTP and JSON response."""
    try:
        response = session.get(url, params=params, timeout=REQUEST_TIMEOUT)
    except TransportError as error:
        raise SheetsReadError(
            f"Google Sheets {stage} authentication transport failed: {type(error).__name__}"
        ) from error
    except GoogleAuthError as error:
        raise SheetsAuthenticationError(
            f"Google Sheets {stage} authentication failed: {type(error).__name__}"
        ) from error
    except requests.exceptions.Timeout as error:
        raise SheetsTimeoutError(f"Google Sheets {stage} request timed out") from error
    except requests.exceptions.RequestException as error:
        raise SheetsReadError(
            f"Google Sheets {stage} request failed: {type(error).__name__}"
        ) from error

    try:
        status_code = getattr(response, "status_code", None)
        if not isinstance(status_code, int):
            raise InvalidSheetsResponseError(
                f"Google Sheets {stage} response has no valid HTTP status"
            )
        if not 200 <= status_code < 300:
            raise SheetsHTTPError(
                f"Google Sheets {stage} request returned HTTP {status_code}"
            )
        try:
            payload = response.json()
        except ValueError as error:
            raise InvalidSheetsResponseError(
                f"Google Sheets {stage} response is not valid JSON"
            ) from error
        if not isinstance(payload, Mapping):
            raise InvalidSheetsResponseError(
                f"Google Sheets {stage} response must be a JSON object"
            )
        return payload
    finally:
        close = getattr(response, "close", None)
        if callable(close):
            close()


class GoogleSheetsReader:
    """Read one configured worksheet and return a structurally validated Snapshot.

    ``Snapshot.complete`` means the one Values API request completed successfully
    and its response shape, range, schema, and cell types passed local validation.
    Values.get has no pagination contract or completeness token, so this cannot
    prove that the service did not silently truncate a syntactically plausible
    response. The reader does not invent paging behavior.
    """

    def __init__(self, service: Any, config: SheetSourceConfig) -> None:
        if not isinstance(config, SheetSourceConfig):
            raise SheetsReaderError("config must be a validated SheetSourceConfig")
        self._service = service
        self._config = config

    def read_snapshot(self) -> Snapshot:
        spreadsheet_path = quote(self._config.spreadsheet_id, safe="")
        metadata = _request_json(
            self._service,
            f"{GOOGLE_SHEETS_API_BASE}/{spreadsheet_path}",
            params={"fields": "properties.title,sheets.properties(sheetId,title)"},
            stage="metadata",
        )
        metadata_sheets = metadata.get("sheets")
        if not isinstance(metadata_sheets, list):
            raise InvalidSheetsResponseError("Spreadsheet metadata has no valid sheets list")
        matching: list[Mapping[str, Any]] = []
        for item in metadata_sheets:
            if not isinstance(item, Mapping):
                raise InvalidSheetsResponseError("Spreadsheet metadata contains an invalid sheet entry")
            properties = item.get("properties")
            if not isinstance(properties, Mapping):
                raise InvalidSheetsResponseError("Spreadsheet metadata contains invalid sheet properties")
            if properties.get("sheetId") == self._config.worksheet_gid:
                matching.append(properties)
        if not matching:
            raise WorksheetNotFoundError(
                f"Worksheet GID {self._config.worksheet_gid} was not found"
            )
        if len(matching) != 1:
            raise InvalidSheetsResponseError("Worksheet GID is duplicated in spreadsheet metadata")
        actual_title = matching[0].get("title")
        if actual_title != self._config.worksheet_name:
            raise WorksheetNameMismatchError(
                f"GID {self._config.worksheet_gid} has title {actual_title!r}; "
                f"configured title is {self._config.worksheet_name!r}"
            )

        a1_range = f"{_quote_sheet_title(self._config.worksheet_name)}!A:{_column_name(self._config.width)}"
        response = _request_json(
            self._service,
            f"{GOOGLE_SHEETS_API_BASE}/{spreadsheet_path}/values/{quote(a1_range, safe='')}",
            params={
                "majorDimension": "ROWS",
                "valueRenderOption": self._config.render_option,
            },
            stage="values",
        )
        # These are not documented completeness guarantees for Values.get. Treat
        # explicit warning markers defensively, but their absence proves nothing.
        if response.get("incomplete") is True or response.get("truncated") is True:
            raise IncompleteSheetsResponseError("Values API marked the response incomplete")
        if response.get("nextPageToken"):
            raise InvalidSheetsResponseError(
                "Unexpected pagination marker; Values API pagination is unsupported"
            )
        if response.get("majorDimension") != "ROWS":
            raise InvalidSheetsResponseError("Values response majorDimension is not ROWS")
        _validate_response_range(
            response.get("range"), self._config.worksheet_name, self._config.width
        )
        values = response.get("values")
        if not isinstance(values, list):
            raise InvalidSheetsResponseError("Values response must contain a rows list")
        if not values:
            raise IncompleteSheetsResponseError("Values response is empty and has no header row")
        if any(not isinstance(row, list) for row in values):
            raise InvalidSheetsResponseError("Values response contains a non-row entry")

        headers = values[0]
        data_rows = values[1:]
        try:
            return capture_snapshot(
                headers,
                data_rows,
                expected_headers=self._config.headers,
                expected_width=self._config.width,
                complete=True,
                render_option=self._config.render_option,
                first_data_row_number=2,
            )
        except SnapshotError:
            # capture_snapshot raises before returning any Snapshot, so an invalid
            # API payload can never escape as complete data.
            raise


def _column_name(number: int) -> str:
    if number < 1:
        raise ValueError("Column number must be positive")
    result = ""
    while number:
        number, remainder = divmod(number - 1, 26)
        result = chr(ord("A") + remainder) + result
    return result
