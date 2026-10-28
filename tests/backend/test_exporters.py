from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BACKEND_SRC = ROOT / "backend" / "src"
sys.path.insert(0, str(BACKEND_SRC))

from multi_asr_backend.exporters import ExportError, _timeline_items, write_exports  # noqa: E402


class ExportTests(unittest.TestCase):
    def _write_input(self, directory: str, *, include_words: bool = True) -> Path:
        data = {
            "text": "Hello world.",
            "language": "English",
            "selectionStartSeconds": 10.0,
            "segments": [
                {"text": "Hello world.", "startSeconds": 10.0, "endSeconds": 12.345}
            ],
        }
        if include_words:
            data["words"] = [
                {"text": "Hello", "startSeconds": 10.1, "endSeconds": 10.5},
                {"text": "world", "startSeconds": 10.6, "endSeconds": 11.2},
            ]
        path = Path(directory) / "result.json"
        path.write_text(json.dumps(data), encoding="utf-8")
        return path

    def test_all_formats_share_selection_timeline(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = self._write_input(directory)
            output = Path(directory) / "exports"
            result = write_exports(
                source,
                output=output,
                export_format="all",
                timeline="selection",
            )

            self.assertEqual(len(result["files"]), 6)
            self.assertEqual((output / "result.txt").read_text(), "Hello world.\n")
            self.assertIn(
                "[00:00:00.000 --> 00:00:02.345] Hello world.",
                (output / "result.timestamps.txt").read_text(),
            )
            self.assertIn("0.100\t0.500\tHello", (output / "result.tsv").read_text())
            self.assertIn(
                "00:00:00,000 --> 00:00:02,345",
                (output / "result.srt").read_text(),
            )
            self.assertTrue((output / "result.vtt").read_text().startswith("WEBVTT\n"))
            exported_json = json.loads((output / "result.json").read_text())
            self.assertEqual(exported_json["segments"][0]["startSeconds"], 0.0)
            self.assertEqual(exported_json["words"][1]["endSeconds"], 1.2)

    def test_source_timeline_is_preserved(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = self._write_input(directory)
            output = Path(directory) / "result.srt"
            write_exports(source, output=output, export_format="srt", timeline="source")
            self.assertIn("00:00:10,000 --> 00:00:12,345", output.read_text())

    def test_selection_json_round_trip_restores_source_and_does_not_shift_twice(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = self._write_input(directory)
            selection = Path(directory) / "selection.json"
            restored = Path(directory) / "restored.json"
            repeated = Path(directory) / "repeated.json"
            write_exports(source, output=selection, export_format="json", timeline="selection")
            write_exports(selection, output=restored, export_format="json", timeline="source")
            write_exports(selection, output=repeated, export_format="json", timeline="selection")
            original, source_again = json.loads(source.read_text()), json.loads(restored.read_text())
            self.assertEqual(source_again["segments"], original["segments"])
            self.assertEqual(source_again["words"], original["words"])
            self.assertEqual(source_again["timeline"], "source")
            self.assertEqual(json.loads(repeated.read_text()), json.loads(selection.read_text()))

    def test_selection_input_requires_an_explicit_valid_origin(self) -> None:
        for marker in ("missing", None, True, -1, 1e308, "Infinity", []):
            with self.subTest(origin=marker), tempfile.TemporaryDirectory() as directory:
                source = self._write_input(directory)
                data = json.loads(source.read_text())
                data["timeline"] = "selection"
                if marker == "missing":
                    data.pop("selectionStartSeconds")
                else:
                    data["selectionStartSeconds"] = marker
                source.write_text(json.dumps(data))
                output = Path(directory) / "output.json"
                with self.assertRaises(ExportError) as raised:
                    write_exports(source, output=output, export_format="json")
                self.assertEqual(raised.exception.code, "invalid_input")
                self.assertFalse(output.exists())

    def test_unknown_input_timeline_is_rejected_before_output(self) -> None:
        for timeline in ("original-file", "unknown", False, [], {}):
            with self.subTest(timeline=timeline), tempfile.TemporaryDirectory() as directory:
                source = self._write_input(directory)
                data = json.loads(source.read_text())
                data["timeline"] = timeline
                source.write_text(json.dumps(data))
                output = Path(directory) / "output.json"
                with self.assertRaises(ExportError) as raised:
                    write_exports(source, output=output, export_format="json")
                self.assertEqual(raised.exception.code, "invalid_input")
                self.assertFalse(output.exists())

    def test_malformed_segment_text_and_boolean_times_are_not_coerced(self) -> None:
        for field, value in (("text", None), ("text", 3), ("startSeconds", True), ("endSeconds", False)):
            with self.subTest(field=field, value=value), tempfile.TemporaryDirectory() as directory:
                source = self._write_input(directory)
                data = json.loads(source.read_text())
                data["segments"][0][field] = value
                source.write_text(json.dumps(data))
                output = Path(directory) / "output.srt"
                with self.assertRaises(ExportError) as raised:
                    write_exports(source, output=output, export_format="srt")
                self.assertEqual(raised.exception.code, "invalid_input")
                self.assertFalse(output.exists())

    def test_selection_restoration_overflow_is_rejected_before_output(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = self._write_input(directory, include_words=False)
            data = json.loads(source.read_text())
            data.update(timeline="selection", selectionStartSeconds=1e305)
            data["segments"][0].update(startSeconds=1e305, endSeconds=1e305)
            source.write_text(json.dumps(data))
            output = Path(directory) / "output.json"
            with self.assertRaises(ExportError) as raised:
                write_exports(source, output=output, export_format="json")
            self.assertEqual(raised.exception.code, "invalid_timeline")
            self.assertFalse(output.exists())

    def test_tsv_requires_real_word_timestamps(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = self._write_input(directory, include_words=False)
            with self.assertRaises(ExportError) as raised:
                write_exports(
                    source,
                    output=Path(directory) / "result.tsv",
                    export_format="tsv",
                )
        self.assertEqual(raised.exception.code, "missing_words")

    def test_default_format_is_timed_text_at_exact_custom_path(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = self._write_input(directory)
            output = Path(directory) / "Meeting.final.txt"
            result = write_exports(source, output=output)

            self.assertEqual(
                result["files"],
                [{"format": "txt_timed", "path": str(output.resolve())}],
            )
            self.assertIn("[00:00:10.000", output.read_text())

    def test_existing_single_file_requires_explicit_overwrite(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = self._write_input(directory)
            output = Path(directory) / "custom.srt"
            output.write_text("keep", encoding="utf-8")

            with self.assertRaises(ExportError) as raised:
                write_exports(source, output=output, export_format="srt")
            self.assertEqual(raised.exception.code, "output_exists")
            self.assertEqual(output.read_text(), "keep")

            write_exports(source, output=output, export_format="srt", overwrite=True)
            self.assertIn("00:00:10,000", output.read_text())

    def test_all_without_words_writes_five_formats_to_named_folder(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = self._write_input(directory, include_words=False)
            output = Path(directory) / "客户访谈导出"
            result = write_exports(source, output=output, export_format="all")

            self.assertEqual(len(result["files"]), 5)
            self.assertNotIn("tsv", {item["format"] for item in result["files"]})
            self.assertTrue(
                all(Path(item["path"]).parent == output.resolve() for item in result["files"])
            )

    def test_existing_all_folder_requires_confirmation_and_preserves_other_files(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = self._write_input(directory)
            output = Path(directory) / "named-folder"
            output.mkdir()
            unrelated = output / "keep.me"
            unrelated.write_text("keep", encoding="utf-8")

            with self.assertRaises(ExportError) as raised:
                write_exports(source, output=output, export_format="all")
            self.assertEqual(raised.exception.code, "output_exists")

            result = write_exports(
                source,
                output=output,
                export_format="all",
                overwrite=True,
            )
            self.assertEqual(len(result["files"]), 6)
            self.assertEqual(unrelated.read_text(), "keep")

    def test_output_target_type_must_match_format(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = self._write_input(directory)
            folder = Path(directory) / "folder"
            folder.mkdir()
            with self.assertRaises(ExportError) as single:
                write_exports(source, output=folder, export_format="srt", overwrite=True)
            self.assertEqual(single.exception.code, "invalid_output_target")

            file_path = Path(directory) / "not-a-folder"
            file_path.write_text("keep", encoding="utf-8")
            with self.assertRaises(ExportError) as all_formats:
                write_exports(source, output=file_path, export_format="all", overwrite=True)
            self.assertEqual(all_formats.exception.code, "invalid_output_target")

    def test_reversed_timeline_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = self._write_input(directory)
            data = json.loads(source.read_text())
            data["segments"][0]["endSeconds"] = 9.0
            source.write_text(json.dumps(data))
            with self.assertRaises(ExportError) as raised:
                write_exports(source, output=Path(directory) / "result.srt", export_format="srt")
        self.assertEqual(raised.exception.code, "invalid_timeline")

    def test_non_finite_numbers_are_rejected_before_output_is_written(self) -> None:
        for value in (float("nan"), float("inf"), -float("inf"), "NaN", "Infinity", "-Infinity", 1e308):
            for field in ("startSeconds", "endSeconds"):
                with self.subTest(value=value, field=field), tempfile.TemporaryDirectory() as directory:
                    source = self._write_input(directory)
                    data = json.loads(source.read_text())
                    data["segments"][0][field] = value
                    source.write_text(json.dumps(data))
                    output = Path(directory) / "output.srt"
                    with self.assertRaises(ExportError):
                        write_exports(source, output=output, export_format="srt")
                    self.assertFalse(output.exists())

    def test_non_finite_selection_time_is_rejected_on_source_timeline_too(self) -> None:
        for field in ("selectionStartSeconds", "selectionEndSeconds"):
            with self.subTest(field=field), tempfile.TemporaryDirectory() as directory:
                source = self._write_input(directory)
                data = json.loads(source.read_text())
                data[field] = "Infinity"
                source.write_text(json.dumps(data))
                with self.assertRaises(ExportError) as raised:
                    write_exports(source, output=Path(directory) / "output.json", export_format="json")
                self.assertEqual(raised.exception.code, "invalid_input")

    def test_zero_duration_words_remain_exportable(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = self._write_input(directory)
            data = json.loads(source.read_text())
            data["words"][0]["endSeconds"] = data["words"][0]["startSeconds"]
            source.write_text(json.dumps(data))
            output = Path(directory) / "output.tsv"
            write_exports(source, output=output, export_format="tsv")
            self.assertIn("10.100\t10.100\tHello", output.read_text())

    def test_finite_seconds_that_overflow_millisecond_scaling_are_structured_errors(self) -> None:
        with self.assertRaises(ExportError) as raised:
            _timeline_items([{"text": "word", "startSeconds": 1e308, "endSeconds": 1e308}], offset=0, label="segments")
        self.assertEqual(raised.exception.code, "invalid_timeline")

    def test_offset_subtraction_overflow_is_a_structured_error_before_rounding(self) -> None:
        with self.assertRaises(ExportError) as raised:
            _timeline_items([{"text": "word", "startSeconds": -1e308, "endSeconds": 1e308}], offset=1e308, label="segments")
        self.assertEqual(raised.exception.code, "invalid_timeline")


if __name__ == "__main__":
    unittest.main()
