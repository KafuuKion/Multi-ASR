from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BACKEND_SRC = ROOT / "backend" / "src"
sys.path.insert(0, str(BACKEND_SRC))

from multi_asr_backend.exporters import ExportError, write_exports  # noqa: E402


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
            result = write_exports(source, output=output, timeline="selection")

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

    def test_reversed_timeline_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = self._write_input(directory)
            data = json.loads(source.read_text())
            data["segments"][0]["endSeconds"] = 9.0
            source.write_text(json.dumps(data))
            with self.assertRaises(ExportError) as raised:
                write_exports(source, output=Path(directory) / "result.srt", export_format="srt")
        self.assertEqual(raised.exception.code, "invalid_timeline")


if __name__ == "__main__":
    unittest.main()
