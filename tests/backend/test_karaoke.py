from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path

from multi_asr_backend.karaoke import KaraokeError, write_karaoke_export


class KaraokeExportTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.input = self.root / "karaoke.json"
        self.input.write_text(
            json.dumps(
                {
                    "lines": [
                        {
                            "id": "line-1",
                            "text": "君の声",
                            "language": "ja",
                            "singerID": "lead",
                            "boundary": {"startSeconds": 1.0, "endSeconds": 3.0, "state": "manual"},
                        }
                    ],
                    "units": [
                        {
                            "id": "unit-1",
                            "lineID": "line-1",
                            "text": "君",
                            "ruby": "きみ",
                            "romanization": "kimi",
                            "level": "word",
                            "boundary": {"startSeconds": 1.0, "endSeconds": 1.5, "state": "aligned"},
                        },
                        {
                            "id": "unit-2",
                            "lineID": "line-1",
                            "text": "の声",
                            "ruby": "こえ",
                            "romanization": "no koe",
                            "level": "word",
                            "boundary": {"startSeconds": 1.5, "endSeconds": 3.0, "state": "manual"},
                        },
                    ],
                    "singers": [
                        {"id": "lead", "name": "主唱", "baseColorHex": "#F5F7F8", "wipeColorHex": "#35C7C3"}
                    ],
                    "style": {
                        "fontName": "Hiragino Sans",
                        "fontSize": 42,
                        "isBold": True,
                        "outlineWidth": 3,
                        "shadowDepth": 1,
                        "verticalPosition": "bottom",
                        "marginVertical": 60,
                    },
                    "preview": {"showsRuby": True, "showsRomanization": False, "showsSafeArea": False},
                },
                ensure_ascii=False,
            ),
            encoding="utf-8",
        )

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def test_ass_contains_singer_style_ruby_and_karaoke_tags(self) -> None:
        output = self.root / "song.ass"
        result = write_karaoke_export(self.input, output=output, export_format="ass")
        rendered = output.read_text(encoding="utf-8")
        self.assertEqual(result["event"], "karaoke.export.result")
        self.assertIn("Style: Singer_lead", rendered)
        self.assertIn("きみ こえ", rendered)
        self.assertIn(r"{\kf50}君", rendered)
        self.assertIn(r"{\kf150}の声", rendered)

    def test_enhanced_lrc_contains_line_and_unit_timestamps(self) -> None:
        output = self.root / "song.lrc"
        write_karaoke_export(self.input, output=output, export_format="lrc")
        self.assertEqual(output.read_text(encoding="utf-8"), "[00:01.00]<00:01.00>君<00:01.50>の声\n")

    def test_unresolved_units_do_not_create_fake_karaoke_tags(self) -> None:
        data = json.loads(self.input.read_text(encoding="utf-8"))
        for unit in data["units"]:
            unit["boundary"]["state"] = "unresolved"
        self.input.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
        output = self.root / "song.ass"
        write_karaoke_export(self.input, output=output, export_format="ass")
        self.assertNotIn(r"\kf", output.read_text(encoding="utf-8"))

    def test_existing_output_requires_explicit_overwrite(self) -> None:
        output = self.root / "song.json"
        output.write_text("existing", encoding="utf-8")
        with self.assertRaises(KaraokeError) as raised:
            write_karaoke_export(self.input, output=output, export_format="json")
        self.assertEqual(raised.exception.code, "output_exists")
        write_karaoke_export(self.input, output=output, export_format="json", overwrite=True)
        self.assertIn('"lines"', output.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
