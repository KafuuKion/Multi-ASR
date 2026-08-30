from __future__ import annotations

import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from multi_asr_backend.karaoke import KaraokeError, render_karaoke_video, write_karaoke_export
from multi_asr_backend.media_probe import build_file_probe_result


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


    @unittest.skipUnless(
        shutil.which("ffmpeg") and shutil.which("ffprobe"),
        "FFmpeg and ffprobe are required",
    )
    def test_video_render_burns_subtitles_and_preserves_audio_stream(self) -> None:
        source = self.root / "source.mp4"
        output = self.root / "rendered.mp4"
        subprocess.run(
            [
                shutil.which("ffmpeg") or "ffmpeg",
                "-nostdin",
                "-hide_banner",
                "-loglevel",
                "error",
                "-f",
                "lavfi",
                "-i",
                "color=c=blue:s=160x90:r=10:d=3.2",
                "-f",
                "lavfi",
                "-i",
                "sine=frequency=440:sample_rate=48000:duration=3.2",
                "-shortest",
                "-c:v",
                "mpeg4",
                "-c:a",
                "aac",
                "-y",
                str(source),
            ],
            check=True,
        )

        result = render_karaoke_video(self.input, media=source, output=output)
        probe = build_file_probe_result(output)

        self.assertEqual(result["event"], "karaoke.render.result")
        self.assertEqual(result["renderer"], "svg-overlay")
        self.assertEqual(result["audioMode"], "transcoded")
        self.assertTrue(output.is_file())
        self.assertEqual(probe["file"]["videoStreamCount"], 1)
        self.assertEqual(probe["file"]["audioStreamCount"], 1)

        def frame_rgb(path: Path, seconds: float) -> bytes:
            completed = subprocess.run(
                [
                    shutil.which("ffmpeg") or "ffmpeg",
                    "-nostdin",
                    "-hide_banner",
                    "-loglevel",
                    "error",
                    "-ss",
                    str(seconds),
                    "-i",
                    str(path),
                    "-frames:v",
                    "1",
                    "-f",
                    "rawvideo",
                    "-pix_fmt",
                    "rgb24",
                    "-",
                ],
                check=True,
                capture_output=True,
            )
            return completed.stdout

        source_frame = frame_rgb(source, 2.0)
        early_frame = frame_rgb(output, 1.1)
        late_frame = frame_rgb(output, 2.8)
        self.assertNotEqual(early_frame, source_frame)

        def sung_pixel_count(frame: bytes) -> int:
            return sum(
                1
                for red, green, blue in zip(frame[0::3], frame[1::3], frame[2::3])
                if red < 150 and green > 120 and blue > 110 and abs(green - blue) < 100
            )

        self.assertGreater(sung_pixel_count(late_frame), sung_pixel_count(early_frame))

        mov_output = self.root / "rendered.mov"
        mov_result = render_karaoke_video(self.input, media=source, output=mov_output)
        mov_probe = build_file_probe_result(mov_output)
        self.assertEqual(mov_result["renderer"], "svg-overlay")
        self.assertEqual(mov_probe["file"]["videoStreamCount"], 1)
        self.assertEqual(mov_probe["file"]["audioStreamCount"], 1)

    def test_ass_flattens_advanced_singer_style_to_representative_colours(self) -> None:
        data = json.loads(self.input.read_text(encoding="utf-8"))
        data["singers"][0].update(
            {
                "unsungStyle": {
                    "fill": {
                        "kind": "linearGradient",
                        "solidColorHex": "#E2E9E9",
                        "gradientStops": [
                            {"colorHex": "#112233", "location": 0},
                            {"colorHex": "#445566", "location": 1},
                        ],
                        "angleDegrees": 90,
                    }
                },
                "sungStyle": {
                    "fill": {
                        "kind": "solid",
                        "solidColorHex": "#35C7C3",
                        "gradientStops": [],
                        "angleDegrees": 0,
                    },
                    "outline": {
                        "width": 4.5,
                        "paint": {
                            "kind": "solid",
                            "solidColorHex": "#123456",
                            "gradientStops": [],
                            "angleDegrees": 0,
                        },
                    },
                    "shadow": {
                        "distance": 6,
                        "angleDegrees": 135,
                        "blurRadius": 3,
                        "gamma": 1.2,
                        "paint": {
                            "kind": "solid",
                            "solidColorHex": "#654321",
                            "gradientStops": [],
                            "angleDegrees": 0,
                        },
                    },
                },
            }
        )
        self.input.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
        output = self.root / "advanced.ass"
        write_karaoke_export(self.input, output=output, export_format="ass")
        rendered = output.read_text(encoding="utf-8")
        self.assertIn("gradients and shadow gamma are flattened", rendered)
        self.assertIn("&H00332211", rendered)
        self.assertIn("&H00563412", rendered)
        self.assertIn("&H00214365", rendered)
        self.assertIn(",4.5,6,", rendered)


if __name__ == "__main__":
    unittest.main()
