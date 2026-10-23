from __future__ import annotations

import json
import shutil
import subprocess
import tempfile
import unittest
from collections.abc import Callable
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from multi_asr_backend.karaoke import KaraokeError, _seconds, render_karaoke_video, write_karaoke_export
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


class KaraokeTextOutputTransactionTests(unittest.TestCase):
    """Preserve the only complete lyrics copy across a failed repeat export."""

    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.input = self.root / "input.json"
        self.output = self.root / "lyrics.json"
        self.original = {"lines": [{"id": "line", "text": "Original lyrics"}], "units": [], "singers": [], "style": {"fontSize": 42}, "preview": {"showsRuby": True}}
        self.input.write_text(json.dumps(self.original), encoding="utf-8")
        write_karaoke_export(self.input, output=self.output, export_format="json")
        self.saved = self.output.read_bytes()
        changed = {**self.original, "style": {"fontSize": 64}}
        self.input.write_text(json.dumps(changed), encoding="utf-8")

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def _overwrite(self) -> dict:
        return write_karaoke_export(self.input, output=self.output, export_format="json", overwrite=True)

    def _assert_old_copy_and_no_staging(self) -> None:
        self.assertEqual(self.output.read_bytes(), self.saved)
        self.assertEqual(list(self.root.glob(".multi-asr-lyrics-*")), [])

    def test_failed_repeat_write_preserves_successful_json(self) -> None:
        with patch("multi_asr_backend.karaoke.os.fsync", side_effect=OSError("simulated full disk")):
            with self.assertRaises(KaraokeError) as raised:
                self._overwrite()
        self.assertEqual(raised.exception.code, "output_failed")
        self._assert_old_copy_and_no_staging()

    def test_failed_repeat_publication_preserves_successful_json(self) -> None:
        with patch("multi_asr_backend.karaoke.os.replace", side_effect=PermissionError("simulated publish failure")):
            with self.assertRaises(KaraokeError) as raised:
                self._overwrite()
        self.assertEqual(raised.exception.code, "output_failed")
        self._assert_old_copy_and_no_staging()

    def test_interrupted_repeat_export_preserves_successful_json(self) -> None:
        with patch("multi_asr_backend.karaoke.os.fsync", side_effect=KeyboardInterrupt):
            with self.assertRaises(KeyboardInterrupt):
                self._overwrite()
        self._assert_old_copy_and_no_staging()

    def test_successful_repeat_publication_is_complete_and_on_same_filesystem(self) -> None:
        import os
        replace = os.replace
        def publish(staged: Path, target: Path) -> None:
            self.assertEqual(staged.parent.parent, target.parent)
            self.assertEqual(json.loads(staged.read_text(encoding="utf-8")), json.loads(self.input.read_text(encoding="utf-8")))
            self.assertEqual(target.read_bytes(), self.saved)
            replace(staged, target)
        with patch("multi_asr_backend.karaoke.os.replace", side_effect=publish):
            result = self._overwrite()
        self.assertEqual(result["event"], "karaoke.export.result")
        self.assertEqual(json.loads(self.output.read_text(encoding="utf-8")), json.loads(self.input.read_text(encoding="utf-8")))
        self.assertEqual(list(self.root.glob(".multi-asr-lyrics-*")), [])


class KaraokeOutputTransactionTests(unittest.TestCase):
    """Exercise output transactions without launching FFmpeg or loading models."""

    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.input = self.root / "project.json"
        self.input.write_text(json.dumps({"lines": []}), encoding="utf-8")
        self.media = self.root / "source.mp4"
        self.media.write_bytes(b"source")
        self.output = self.root / "export folder" / "song.mp4"
        self.staging_paths: list[Path] = []
        self.children: list[tuple[list[str], Path]] = []

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def _render(self, *, returncode: int = 0, replace_error: OSError | None = None, filters: set[str] | None = None) -> dict:
        def fake_process(command: list[str], **kwargs: object) -> SimpleNamespace:
            staging = Path(command[-1])
            self.staging_paths.append(staging)
            cwd = Path(kwargs["cwd"])
            self.children.append((command, cwd))
            if "-vf" in command:
                self.assertTrue((cwd / "subtitles.ass").is_file())
            staging.write_bytes(b"rendered-video")
            return SimpleNamespace(
                returncode=returncode,
                communicate=lambda: ("", "simulated render failure" if returncode else ""),
                poll=lambda: returncode,
            )

        with (
            patch("multi_asr_backend.karaoke.shutil.which", return_value="/mock/ffmpeg"),
            patch("multi_asr_backend.karaoke._ffmpeg_filter_names", return_value={"ass"} if filters is None else filters),
            patch("multi_asr_backend.karaoke.subprocess.Popen", side_effect=fake_process),
        ):
            if replace_error is not None:
                with patch("multi_asr_backend.karaoke.os.replace", side_effect=replace_error):
                    return render_karaoke_video(self.input, media=self.media, output=self.output, overwrite=True)
            return render_karaoke_video(self.input, media=self.media, output=self.output, overwrite=True)

    def _assert_staging_cleaned(self) -> None:
        self.assertEqual(len(self.staging_paths), 1)
        self.assertFalse(self.staging_paths[0].parent.exists())

    def test_video_is_staged_on_destination_filesystem_and_published(self) -> None:
        result = self._render()
        self.assertEqual(result["event"], "karaoke.render.result")
        self.assertEqual(self.output.read_bytes(), b"rendered-video")
        self.assertEqual(self.staging_paths[0].parent.parent, self.output.parent.resolve())
        command = self.children[0][0]
        for option in ("-threads", "-filter_threads", "-filter_complex_threads"):
            self.assertIn(option, command)
            self.assertTrue(all(command[index + 1] == "1" for index, value in enumerate(command) if value == option))
        self._assert_staging_cleaned()

    def test_render_failure_preserves_existing_output_and_cleans_staging(self) -> None:
        self.output.parent.mkdir()
        self.output.write_bytes(b"existing-video")
        with self.assertRaises(KaraokeError) as raised:
            self._render(returncode=1)
        self.assertEqual(raised.exception.code, "render_failed")
        self.assertEqual(self.output.read_bytes(), b"existing-video")
        self._assert_staging_cleaned()

    def test_publish_failure_is_structured_and_preserves_existing_output(self) -> None:
        self.output.parent.mkdir()
        self.output.write_bytes(b"existing-video")
        with self.assertRaises(KaraokeError) as raised:
            self._render(replace_error=PermissionError("simulated destination failure"))
        self.assertEqual(raised.exception.code, "output_failed")
        self.assertEqual(self.output.read_bytes(), b"existing-video")
        self._assert_staging_cleaned()

    def test_output_directory_is_rejected_before_render(self) -> None:
        self.output.mkdir(parents=True)
        with self.assertRaises(KaraokeError) as raised:
            self._render()
        self.assertEqual(raised.exception.code, "invalid_output")
        self.assertEqual(self.staging_paths, [])

    def test_special_destination_names_do_not_enter_subtitle_filter(self) -> None:
        for parent_name in ("Bob's Videos", "video:archive", "中文导出"):
            with self.subTest(parent_name=parent_name):
                self.output = self.root / parent_name / "song.mp4"
                self.staging_paths = []
                self.children = []
                self._render()
                command, cwd = self.children[0]
                subtitle_filter = command[command.index("-vf") + 1]
                self.assertEqual(subtitle_filter, "ass=filename=subtitles.ass")
                self.assertNotIn(str(self.output.parent), subtitle_filter)
                self.assertEqual(cwd, self.staging_paths[0].parent)
                self.assertEqual(self.output.read_bytes(), b"rendered-video")
                self._assert_staging_cleaned()

    def test_svg_fallback_keeps_absolute_media_and_output_paths(self) -> None:
        self.output = self.root / "Bob's 视频:archive" / "song.mp4"

        def fake_overlay(_data: dict, source: Path, media: Path, temporary: Path, output: Path, ffmpeg: str, run_child: Callable[[list[str], Path], None]) -> dict:
            self.assertTrue(all(path.is_absolute() for path in (source, media, temporary, output)))
            run_child([ffmpeg, "-i", str(media), "-y", str(output)], source)
            return {"renderer": "svg-overlay", "audioMode": "transcoded"}

        with patch("multi_asr_backend.karaoke_video_fallback.render_svg_overlay", side_effect=fake_overlay):
            result = self._render(filters=set())

        self.assertEqual(result["renderer"], "svg-overlay")
        command, cwd = self.children[0]
        self.assertEqual(Path(command[command.index("-i") + 1]), self.media.resolve())
        for option in ("-threads", "-filter_threads", "-filter_complex_threads"):
            self.assertEqual(command[command.index(option) + 1], "1")
        self.assertEqual(cwd, self.staging_paths[0].parent)
        self.assertEqual(self.output.read_bytes(), b"rendered-video")
        self._assert_staging_cleaned()


class KaraokeFiniteInputTests(unittest.TestCase):
    def test_finite_seconds_that_overflow_centisecond_scaling_are_structured_errors(self) -> None:
        with self.assertRaises(KaraokeError) as raised:
            _seconds(1e308, "startSeconds", Path("project.json"))
        self.assertEqual(raised.exception.code, "invalid_timeline")

    def test_non_finite_boundaries_are_structured_errors_for_all_formats(self) -> None:
        for value in (float("nan"), float("inf"), -float("inf"), "NaN", "Infinity", "-Infinity", 1e308):
            for export_format in ("ass", "lrc"):
                with self.subTest(value=value, export_format=export_format), tempfile.TemporaryDirectory() as directory:
                    source = Path(directory) / "project.json"
                    source.write_text(json.dumps({"lines": [{"text": "word", "boundary": {"startSeconds": value, "endSeconds": 2}}]}))
                    output = Path(directory) / f"output.{export_format}"
                    with self.assertRaises(KaraokeError):
                        write_karaoke_export(source, output=output, export_format=export_format)
                    self.assertFalse(output.exists())

    def test_json_export_rejects_non_standard_non_finite_literals(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "project.json"
            source.write_text('{"lines": [], "style": {"fontSize": 1e999}}')
            with self.assertRaises(KaraokeError) as raised:
                write_karaoke_export(source, output=Path(directory) / "output.json", export_format="json")
            self.assertEqual(raised.exception.code, "invalid_input")

    def test_non_finite_style_values_are_rejected_and_zero_remains_zero(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "project.json"
            output = Path(directory) / "output.ass"
            for key in ("fontSize", "outlineWidth", "shadowDepth", "marginVertical"):
                with self.subTest(key=key):
                    source.write_text(json.dumps({"lines": [], "style": {key: "Infinity"}}))
                    with self.assertRaises(KaraokeError) as raised:
                        write_karaoke_export(source, output=output, export_format="ass")
                    self.assertEqual(raised.exception.code, "invalid_style")
                    self.assertFalse(output.exists())
            source.write_text(json.dumps({"lines": [], "style": {"outlineWidth": 0, "shadowDepth": 0, "marginVertical": 0}}))
            write_karaoke_export(source, output=output, export_format="ass")
            self.assertIn(",0,0,2,40,40,0,1", output.read_text())

    def test_non_finite_gradient_location_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "project.json"
            source.write_text(json.dumps({"lines": [], "singers": [{"id": "lead", "unsungStyle": {"fill": {"kind": "linearGradient", "gradientStops": [{"location": "NaN"}]}}}]}))
            with self.assertRaises(KaraokeError) as raised:
                write_karaoke_export(source, output=Path(directory) / "output.ass", export_format="ass")
            self.assertEqual(raised.exception.code, "invalid_style")


if __name__ == "__main__":
    unittest.main()
