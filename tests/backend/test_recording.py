from __future__ import annotations

import contextlib
import io
import json
import signal
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "backend" / "src"))

from multi_asr_backend.__main__ import main  # noqa: E402
from multi_asr_backend.media_probe import MediaProbeError  # noqa: E402
from multi_asr_backend.recording import (  # noqa: E402
    RecordingCancelled,
    RecordingError,
    convert_recording,
)


class RecordingConversionTests(unittest.TestCase):
    """Verify conversion transactions with mocked probe and encoder processes."""

    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.source = self.root / "master.wav"
        self.source.write_bytes(b"original-master")
        self.output = self.root / "recording exports" / "converted.m4a"
        self.commands: list[list[str]] = []
        self.staging_paths: list[Path] = []

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def _probe(self, path: Path, *, pcm_wav: bool = True, output_rate: int = 48_000) -> dict:
        is_source = path == self.source.resolve()
        return {
            "file": {
                "formatNames": ["wav"] if is_source and pcm_wav else ["mov", "mp4", "m4a"],
                "audioStreamCount": 1,
                "videoStreamCount": 0,
            },
            "streams": [{
                "type": "audio",
                "codecName": "pcm_f32le" if is_source and pcm_wav else "aac",
                "sampleRateHz": 44_100 if is_source else output_rate,
                "channels": 2,
            }],
        }

    def _convert(
        self,
        *,
        recording_format: str = "m4a",
        returncode: int = 0,
        pcm_wav: bool = True,
        create_output: bool = True,
        cancel: bool = False,
        concurrent_output: bool = False,
        overwrite: bool = False,
    ) -> dict:
        def fake_process(command: list[str], **kwargs: object) -> SimpleNamespace:
            self.commands.append(command)
            staging = Path(command[-1])
            self.staging_paths.append(staging)
            self.assertTrue(kwargs["start_new_session"])
            self.assertEqual(kwargs["stdin"], -3)  # subprocess.DEVNULL
            if create_output:
                staging.write_bytes(b"converted-recording")
            if concurrent_output:
                self.output.write_bytes(b"concurrent-output")

            def communicate() -> tuple[None, str]:
                if cancel:
                    signal.getsignal(signal.SIGTERM)(signal.SIGTERM, None)
                return None, "simulated encoder failure" if returncode else ""

            return SimpleNamespace(returncode=returncode, communicate=communicate, wait=lambda: returncode, pid=987654)

        with (
            patch("multi_asr_backend.recording.build_file_probe_result", side_effect=lambda path: self._probe(path, pcm_wav=pcm_wav)),
            patch("multi_asr_backend.recording.shutil.which", return_value="/mock/ffmpeg"),
            patch("multi_asr_backend.recording.subprocess.Popen", side_effect=fake_process),
            patch("multi_asr_backend.recording._stop_child"),
        ):
            return convert_recording(self.source, output=self.output, recording_format=recording_format, overwrite=overwrite)

    def _assert_staging_cleaned(self) -> None:
        self.assertEqual(len(self.staging_paths), 1)
        self.assertEqual(self.staging_paths[0].parent.parent, self.output.parent.resolve())
        self.assertFalse(self.staging_paths[0].parent.exists())

    def test_conversion_uses_one_thread_preserves_master_and_reports_actual_format(self) -> None:
        result = self._convert()
        self.assertEqual(result["event"], "recording.convert.result")
        self.assertEqual(result["format"], "m4a")
        self.assertEqual(result["sampleRateHz"], 48_000)
        self.assertEqual(result["channels"], 2)
        self.assertTrue(result["masterPreserved"])
        self.assertEqual(self.source.read_bytes(), b"original-master")
        self.assertEqual(self.output.read_bytes(), b"converted-recording")
        command = self.commands[0]
        self.assertIn("-nostdin", command)
        self.assertEqual(command[command.index("-c:a") + 1], "aac")
        self.assertNotIn("-ar", command)
        self.assertNotIn("-ac", command)
        self.assertTrue(all(command[index + 1] == "1" for index, item in enumerate(command) if item == "-threads"))
        self._assert_staging_cleaned()

    def test_verified_pcm_wav_is_copied_without_an_encoder(self) -> None:
        self.output = self.output.with_suffix(".wav")
        with (
            patch("multi_asr_backend.recording.build_file_probe_result", side_effect=self._probe),
            patch("multi_asr_backend.recording.shutil.which") as find_encoder,
            patch("multi_asr_backend.recording.subprocess.Popen") as encoder,
        ):
            result = convert_recording(self.source, output=self.output, recording_format="wav")
        self.assertEqual(self.output.read_bytes(), self.source.read_bytes())
        self.assertEqual(result["sampleRateHz"], 44_100)
        find_encoder.assert_not_called()
        encoder.assert_not_called()
        self.assertEqual(list(self.output.parent.glob(".multi-asr-recording-*")), [])

    def test_wav_filename_is_not_sufficient_for_unmodified_copy(self) -> None:
        self.output = self.output.with_suffix(".wav")
        self._convert(recording_format="wav", pcm_wav=False)
        self.assertEqual(self.commands[0][self.commands[0].index("-c:a") + 1], "pcm_f32le")
        self.assertEqual(self.output.read_bytes(), b"converted-recording")

    def test_flac_conversion_uses_lossless_codec(self) -> None:
        self.output = self.output.with_suffix(".flac")
        self._convert(recording_format="flac")
        self.assertEqual(self.commands[0][self.commands[0].index("-c:a") + 1], "flac")

    def test_encoder_failure_preserves_existing_output_and_cleans_staging(self) -> None:
        self.output.parent.mkdir()
        self.output.write_bytes(b"existing-recording")
        with self.assertRaises(RecordingError) as raised:
            self._convert(returncode=1, overwrite=True)
        self.assertEqual(raised.exception.code, "conversion_failed")
        self.assertEqual(self.output.read_bytes(), b"existing-recording")
        self.assertEqual(self.source.read_bytes(), b"original-master")
        self._assert_staging_cleaned()

    def test_cancel_preserves_output_restores_handlers_and_cleans_staging(self) -> None:
        self.output.parent.mkdir()
        self.output.write_bytes(b"existing-recording")
        old_handler = signal.getsignal(signal.SIGTERM)
        with self.assertRaises(RecordingCancelled):
            self._convert(cancel=True, overwrite=True)
        self.assertIs(signal.getsignal(signal.SIGTERM), old_handler)
        self.assertEqual(self.output.read_bytes(), b"existing-recording")
        self.assertEqual(self.source.read_bytes(), b"original-master")
        self._assert_staging_cleaned()

    def test_missing_encoder_output_is_rejected(self) -> None:
        with self.assertRaises(RecordingError) as raised:
            self._convert(create_output=False)
        self.assertEqual(raised.exception.code, "conversion_failed")
        self.assertFalse(self.output.exists())
        self._assert_staging_cleaned()

    def test_publish_failure_preserves_old_output(self) -> None:
        self.output.parent.mkdir()
        self.output.write_bytes(b"existing-recording")
        with patch("multi_asr_backend.recording.os.replace", side_effect=PermissionError("simulated publication failure")):
            with self.assertRaises(RecordingError) as raised:
                self._convert(overwrite=True)
        self.assertEqual(raised.exception.code, "output_failed")
        self.assertEqual(self.output.read_bytes(), b"existing-recording")
        self._assert_staging_cleaned()

    def test_no_overwrite_is_atomic_when_another_writer_creates_target(self) -> None:
        with self.assertRaises(RecordingError) as raised:
            self._convert(concurrent_output=True)
        self.assertEqual(raised.exception.code, "output_exists")
        self.assertEqual(self.output.read_bytes(), b"concurrent-output")
        self._assert_staging_cleaned()

    def test_existing_output_requires_explicit_overwrite(self) -> None:
        self.output.parent.mkdir()
        self.output.write_bytes(b"existing-recording")
        with self.assertRaises(RecordingError) as raised:
            self._convert()
        self.assertEqual(raised.exception.code, "output_exists")
        self.assertEqual(self.commands, [])

    def test_source_alias_is_rejected_even_with_overwrite(self) -> None:
        with self.assertRaises(RecordingError) as raised:
            convert_recording(self.source, output=self.source, recording_format="wav", overwrite=True)
        self.assertEqual(raised.exception.code, "invalid_output")
        self.assertEqual(self.source.read_bytes(), b"original-master")

    def test_probe_failure_is_structured_before_encoding(self) -> None:
        with patch("multi_asr_backend.recording.build_file_probe_result", side_effect=MediaProbeError("ffprobe_failed", "simulated probe failure", self.source)):
            with self.assertRaises(RecordingError) as raised:
                convert_recording(self.source, output=self.output, recording_format="m4a")
        self.assertEqual(raised.exception.as_event()["event"], "recording.convert.error")
        self.assertEqual(raised.exception.code, "ffprobe_failed")
        self.assertFalse(self.output.parent.exists())

    def test_cli_routes_result_error_and_cancel_to_jsonl(self) -> None:
        arguments = ["recording.convert", str(self.source), "--format", "m4a", "--output", str(self.output)]
        for behavior, exit_code, event in (
            ({"event": "recording.convert.result"}, 0, "recording.convert.result"),
            (RecordingError("test_error", "simulated failure", self.source), 2, "recording.convert.error"),
            (RecordingCancelled(), 130, "recording.convert.canceled"),
        ):
            with self.subTest(event=event):
                stream = io.StringIO()
                configuration = {"side_effect": behavior} if isinstance(behavior, Exception) else {"return_value": behavior}
                with contextlib.redirect_stdout(stream), patch("multi_asr_backend.__main__.convert_recording", **configuration):
                    self.assertEqual(main(arguments), exit_code)
                self.assertEqual(json.loads(stream.getvalue())["event"], event)


if __name__ == "__main__":
    unittest.main()
