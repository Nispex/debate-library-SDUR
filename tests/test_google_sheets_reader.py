from __future__ import annotations

import json
from pathlib import Path
import unittest
from unittest.mock import patch

import requests
from google.oauth2 import service_account

from staging.google_sheets_reader import (
    GOOGLE_SHEETS_READONLY_SCOPE,
    GoogleSheetsReader,
    IncompleteSheetsResponseError,
    InvalidSheetsResponseError,
    SheetsHTTPError,
    SheetsAuthenticationError,
    SheetsReadError,
    SheetsReaderError,
    SheetsTimeoutError,
    SheetSourceConfig,
    WorksheetNameMismatchError,
    WorksheetNotFoundError,
    build_readonly_sheets_service,
    load_source_config,
)
from staging.reconcile import HeaderMismatchError, Snapshot, SnapshotIntegrityError


CONFIG_PATH = (
    Path(__file__).parents[1]
    / "staging"
    / "sources"
    / "entrenamientos-2024-i.v1.json"
)
SOURCE_CONFIG_PATHS = (
    CONFIG_PATH,
    Path(__file__).parents[1] / "staging" / "sources" / "entrenamientos-intensivos-2024-i.v1.json",
    Path(__file__).parents[1] / "staging" / "sources" / "entrenamientos-2024-ii.v1.json",
    Path(__file__).parents[1] / "staging" / "sources" / "proceso-de-seleccion-2024-ii.v1.json",
)


class FakeResponse:
    def __init__(self, payload=None, *, status_code=200, json_error=None):
        self.payload = payload
        self.status_code = status_code
        self.json_error = json_error
        self.closed = False

    def json(self):
        if self.json_error:
            raise self.json_error
        return self.payload

    def close(self):
        self.closed = True


class FakeSheetsService:
    def __init__(
        self, metadata, values=None, *, metadata_error=None, values_error=None,
        metadata_status=200, values_status=200, metadata_json_error=None,
        values_json_error=None,
    ):
        self.metadata_response = FakeResponse(
            metadata, status_code=metadata_status, json_error=metadata_json_error
        )
        self.value_response = FakeResponse(
            values, status_code=values_status, json_error=values_json_error
        )
        self.metadata_error = metadata_error
        self.values_error = values_error
        self.metadata_calls = []
        self.value_calls = []

    def get(self, url, *, params, timeout):
        call = {"url": url, "params": params, "timeout": timeout}
        if "/values/" in url:
            self.value_calls.append(call)
            if self.values_error:
                raise self.values_error
            return self.value_response
        self.metadata_calls.append(call)
        if self.metadata_error:
            raise self.metadata_error
        return self.metadata_response


class SheetsReaderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.config = load_source_config(CONFIG_PATH)
        cls.headers = list(cls.config.headers)

    def metadata(self, *, gid: int | None = None, title: str = "Debates"):
        return {
            "properties": {"title": "Mock spreadsheet"},
            "sheets": [
                {"properties": {"sheetId": 77, "title": "Other"}},
                {
                    "properties": {
                        "sheetId": self.config.worksheet_gid if gid is None else gid,
                        "title": title,
                    }
                },
            ],
        }

    def values_response(self, rows=None):
        return {
            "range": "'Debates'!A1:AH2",
            "majorDimension": "ROWS",
            "values": rows if rows is not None else [self.headers, ["motion"]],
        }

    def reader(self, service):
        return GoogleSheetsReader(service, self.config)

    def test_correct_gid_and_name_read_headers_and_build_snapshot(self):
        service = FakeSheetsService(self.metadata(), self.values_response())
        snapshot = self.reader(service).read_snapshot()
        self.assertIsInstance(snapshot, Snapshot)
        self.assertTrue(snapshot.complete)
        self.assertEqual(snapshot.headers, tuple(self.headers))
        self.assertEqual(snapshot.rows[0].values[0], "motion")
        self.assertEqual(len(snapshot.rows[0].values), 34)
        self.assertTrue(service.metadata_calls[0]["url"].endswith(self.config.spreadsheet_id))
        self.assertEqual(
            service.metadata_calls[0]["params"],
            {"fields": "properties.title,sheets.properties(sheetId,title)"},
        )
        self.assertEqual(service.metadata_calls[0]["timeout"], (5, 30))
        self.assertEqual(
            service.value_calls[0]["params"],
            {"majorDimension": "ROWS", "valueRenderOption": "FORMATTED_VALUE"},
        )
        self.assertTrue(service.value_calls[0]["url"].endswith("%27Debates%27%21A%3AAH"))
        self.assertEqual(service.value_calls[0]["timeout"], (5, 30))

    def test_gid_not_found_stops_before_values_request(self):
        service = FakeSheetsService(self.metadata(gid=999), self.values_response())
        with self.assertRaises(WorksheetNotFoundError):
            self.reader(service).read_snapshot()
        self.assertEqual(service.value_calls, [])

    def test_gid_with_wrong_title_stops_before_values_request(self):
        service = FakeSheetsService(self.metadata(title="Wrong title"), self.values_response())
        with self.assertRaises(WorksheetNameMismatchError):
            self.reader(service).read_snapshot()
        self.assertEqual(service.value_calls, [])

    def test_response_range_must_start_at_a1_and_end_at_configured_column(self):
        for invalid_range in (
            "'Debates'!A5:AH40",
            "'Debates'!B1:AH40",
            "'Debates'!A1:AG40",
            "'Debates'!A1:AH0",
            "'Debates'!A1:AHx",
            "'Debates'!A1:AH01",
            "'Debates'!A1:AH-1",
        ):
            with self.subTest(invalid_range=invalid_range):
                response = self.values_response()
                response["range"] = invalid_range
                service = FakeSheetsService(self.metadata(), response)
                with self.assertRaises((InvalidSheetsResponseError, IncompleteSheetsResponseError)):
                    self.reader(service).read_snapshot()

    def test_response_range_allows_varying_final_row(self):
        for final_row in ("", "1", "40", "987654"):
            with self.subTest(final_row=final_row):
                response = self.values_response([self.headers])
                response["range"] = f"'Debates'!A1:AH{final_row}"
                service = FakeSheetsService(self.metadata(), response)
                result = self.reader(service).read_snapshot()
                self.assertTrue(result.complete)

    def test_exact_headers_are_accepted(self):
        service = FakeSheetsService(self.metadata(), self.values_response([self.headers]))
        result = self.reader(service).read_snapshot()
        self.assertEqual(result.headers, tuple(self.config.headers))
        self.assertEqual(result.rows, ())
        self.assertTrue(result.complete)

    def test_reordered_headers_are_rejected_without_snapshot(self):
        reordered = self.headers[:]
        reordered[0], reordered[1] = reordered[1], reordered[0]
        service = FakeSheetsService(self.metadata(), self.values_response([reordered]))
        with self.assertRaises(HeaderMismatchError):
            self.reader(service).read_snapshot()

    def test_missing_header_is_rejected_without_snapshot(self):
        service = FakeSheetsService(self.metadata(), self.values_response([self.headers[:-1]]))
        with self.assertRaises(HeaderMismatchError):
            self.reader(service).read_snapshot()

    def test_empty_api_response_is_incomplete(self):
        service = FakeSheetsService(self.metadata(), self.values_response([]))
        with self.assertRaises(IncompleteSheetsResponseError):
            self.reader(service).read_snapshot()

    def test_omitted_trailing_data_cells_are_padded(self):
        service = FakeSheetsService(self.metadata(), self.values_response([self.headers, ["x", "y"]]))
        result = self.reader(service).read_snapshot()
        self.assertEqual(result.rows[0].values[:2], ("x", "y"))
        self.assertEqual(result.rows[0].values[2:], ("",) * 32)

    def test_unexpected_cell_type_is_rejected_without_snapshot(self):
        service = FakeSheetsService(
            self.metadata(), self.values_response([self.headers, ["x", 42]])
        )
        with self.assertRaises(SnapshotIntegrityError):
            self.reader(service).read_snapshot()

    def test_authentication_failure_is_reported_without_opening_real_credentials(self):
        with patch.object(
            service_account.Credentials,
            "from_service_account_file",
            side_effect=ValueError("mock authentication failure"),
        ):
            with self.assertRaises(SheetsAuthenticationError):
                build_readonly_sheets_service("unused-test-path")

    def test_builder_uses_readonly_scope_self_signed_jwt_and_authorized_requests(self):
        jwt_credentials = object()
        credentials = unittest.mock.Mock()
        credentials.with_always_use_jwt_access.return_value = jwt_credentials
        with (
            patch.object(
                service_account.Credentials,
                "from_service_account_file",
                return_value=credentials,
            ) as load_credentials,
            patch("google.auth.transport.requests.AuthorizedSession") as authorized_session,
        ):
            result = build_readonly_sheets_service("unused-test-path")
        load_credentials.assert_called_once_with(
            "unused-test-path", scopes=[GOOGLE_SHEETS_READONLY_SCOPE]
        )
        credentials.with_always_use_jwt_access.assert_called_once_with(True)
        authorized_session.assert_called_once_with(jwt_credentials)
        self.assertIs(result, authorized_session.return_value)

    def test_connection_error_does_not_return_snapshot(self):
        service = FakeSheetsService(
            self.metadata(), metadata_error=requests.exceptions.ConnectionError("mock failure")
        )
        with self.assertRaises(SheetsReadError):
            self.reader(service).read_snapshot()
        self.assertEqual(service.value_calls, [])

    def test_timeout_is_reported_clearly(self):
        service = FakeSheetsService(
            self.metadata(), metadata_error=requests.exceptions.Timeout("mock timeout")
        )
        with self.assertRaises(SheetsTimeoutError):
            self.reader(service).read_snapshot()

    def test_http_error_is_reported_without_parsing_body(self):
        service = FakeSheetsService(self.metadata(), metadata_status=403)
        with self.assertRaisesRegex(SheetsHTTPError, "HTTP 403"):
            self.reader(service).read_snapshot()

    def test_invalid_json_is_rejected(self):
        service = FakeSheetsService(self.metadata(), metadata_json_error=ValueError("bad json"))
        with self.assertRaisesRegex(InvalidSheetsResponseError, "valid JSON"):
            self.reader(service).read_snapshot()

    def test_authentication_transport_error_is_reported(self):
        from google.auth.exceptions import RefreshError, TransportError

        service = FakeSheetsService(self.metadata(), metadata_error=RefreshError("mock auth"))
        with self.assertRaises(SheetsAuthenticationError):
            self.reader(service).read_snapshot()
        transport_service = FakeSheetsService(
            self.metadata(), metadata_error=TransportError("mock auth transport")
        )
        with self.assertRaisesRegex(SheetsReadError, "transport failed"):
            self.reader(transport_service).read_snapshot()

    def test_incomplete_or_invalid_api_responses_never_return_snapshot(self):
        responses = [
            {"range": "'Debates'!A1:AH2", "majorDimension": "ROWS", "values": [self.headers], "incomplete": True},
            {"range": "'Debates'!A1:AH2", "majorDimension": "ROWS", "values": [self.headers], "nextPageToken": "next"},
            {"range": "'Debates'!A1:AH2", "majorDimension": "ROWS"},
            {"range": "'Debates'!A1:AH2", "majorDimension": "COLUMNS", "values": [self.headers]},
            {"range": "'Other'!A1:AH2", "majorDimension": "ROWS", "values": [self.headers]},
            {"range": "'Debates'!A1:AI2", "majorDimension": "ROWS", "values": [self.headers]},
            {"range": "'Debates'!A1:AG2", "majorDimension": "ROWS", "values": [self.headers]},
            {"range": "'Debates'!A1:AH2", "majorDimension": "ROWS", "values": [self.headers, "not-a-row"]},
        ]
        for response in responses:
            with self.subTest(response=response):
                service = FakeSheetsService(self.metadata(), response)
                with self.assertRaises((IncompleteSheetsResponseError, InvalidSheetsResponseError)):
                    self.reader(service).read_snapshot()

    def test_values_api_error_is_wrapped(self):
        service = FakeSheetsService(
            self.metadata(),
            values_error=requests.exceptions.ConnectionError("mock API failure"),
        )
        with self.assertRaises(SheetsReadError):
            self.reader(service).read_snapshot()

    def test_config_can_be_constructed_from_loaded_json(self):
        mapping = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
        config = SheetSourceConfig.from_mapping(mapping)
        self.assertEqual(config.width, 34)
        self.assertEqual(len(config.headers), 34)

    def test_all_registered_source_configs_use_the_validated_2024_schema(self):
        configs = [load_source_config(path) for path in SOURCE_CONFIG_PATHS]
        self.assertEqual(
            [config.source_id for config in configs],
            [
                "entrenamientos-2024-i",
                "entrenamientos-intensivos-2024-i",
                "entrenamientos-2024-ii",
                "proceso-de-seleccion-2024-ii",
            ],
        )
        self.assertEqual(len({(config.spreadsheet_id, config.worksheet_gid) for config in configs}), 4)
        self.assertTrue(all(config.worksheet_name == "Debates" for config in configs))
        self.assertTrue(all(config.render_option == "FORMATTED_VALUE" for config in configs))
        self.assertTrue(all(config.width == 34 and config.headers == self.config.headers for config in configs))

    def test_direct_config_construction_runs_the_same_validation(self):
        mapping = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
        valid = SheetSourceConfig.from_mapping(mapping)
        with self.assertRaises(SheetsReaderError):
            SheetSourceConfig(
                schema_version=valid.schema_version,
                source_id=valid.source_id,
                spreadsheet_id=valid.spreadsheet_id,
                worksheet_gid=valid.worksheet_gid,
                worksheet_name=valid.worksheet_name,
                render_option=valid.render_option,
                width=35,
                headers=valid.headers,
            )
        with self.assertRaises(SheetsReaderError):
            GoogleSheetsReader(FakeSheetsService(self.metadata(), self.values_response()), mapping)  # type: ignore[arg-type]

    def test_source_configuration_rejects_invalid_fields_before_reader_creation(self):
        original = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
        invalid_variants = [
            {"schema_version": 0},
            {"schema_version": True},
            {"worksheet_gid": 0},
            {"worksheet_gid": "123"},
            {"width": 0},
            {"source_id": ""},
            {"source_id": 42},
            {"spreadsheet_id": " "},
            {"worksheet_name": None},
            {"headers": "not-an-array"},
            {"headers": ["a", 1]},
            {"headers": [""] * 34},
            {"headers": ["duplicate"] * 34},
            {"headers": original["headers"][:-1]},
            {"render_option": []},
            {"render_option": "FORMULA"},
        ]
        for change in invalid_variants:
            with self.subTest(change=change):
                broken = {**original, **change}
                with self.assertRaises(SheetsReaderError):
                    SheetSourceConfig.from_mapping(broken)


if __name__ == "__main__":
    unittest.main()
