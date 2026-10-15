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
from multi_asr_backend.playback import PlaybackCancelled, PlaybackError, prepare_playback  # noqa: E402


class PlaybackPreparationTests(unittest.TestCase):
    """All probes and encoders are mocked; no media decoding or encoding runs."""

    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name).resolve()
        self.source = self.root / "multiple.mkv"
        self.source.write_bytes(b"original-media")
        self.output = self.root / "Bob's 视频:cache" / "playback.wav"
        self.commands: list[list[str]] = []
        self.staged: list[Path] = []
        self.source_probe = {
            "file": {"formatNames": ["matroska"], "audioStreamCount": 2, "videoStreamCount": 1, "durationSeconds": 30.0},
            "streams": [
                {"index": 0, "type": "video"},
                {"index": 2, "type": "audio", "sampleRateHz": 48_000, "channels": 2},
                {"index": 5, "type": "audio", "sampleRateHz": 48_000, "channels": 2, "startSeconds": 3.0},
            ],
        }

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def _prepare(
        self,
        *,
        audio_stream_index: int | None = 5,
        returncode: int = 0,
        cancel: bool = False,
        overwrite: bool = False,
        concurrent_output: bool = False,
        create_output: bool = True,
        output_sample_rate: int = 48_000,
    ) -> dict:
        def probe(path: Path) -> dict:
            if path == self.source:
                return self.source_probe
            return {
                "file": {"formatNames": ["wav"], "audioStreamCount": 1, "videoStreamCount": 0, "durationSeconds": 30.0},
                "streams": [{"index": 0, "type": "audio", "sampleRateHz": output_sample_rate, "channels": 2}],
            }

        def encode(command: list[str], **kwargs: object) -> SimpleNamespace:
            self.commands.append(command)
            staging = Path(command[-1])
            self.staged.append(staging)
            self.assertTrue(kwargs["start_new_session"])
            if create_output:
                staging.write_bytes(b"prepared-wav")
            if concurrent_output:
                self.output.write_bytes(b"concurrent-cache")

            def communicate() -> tuple[None, str]:
                if cancel:
                    signal.getsignal(signal.SIGTERM)(signal.SIGTERM, None)
                return None, "simulated preparation failure" if returncode else ""

            return SimpleNamespace(communicate=communicate, returncode=returncode, wait=lambda: returncode, pid=987654)

        with (
            patch("multi_asr_backend.playback.build_file_probe_result", side_effect=probe),
            patch("multi_asr_backend.playback.shutil.which", return_value="/mock/ffmpeg"),
            patch("multi_asr_backend.playback.subprocess.Popen", side_effect=encode),
            patch("multi_asr_backend.playback._stop_child"),
        ):
            return prepare_playback(self.source, output=self.output, audio_stream_index=audio_stream_index, overwrite=overwrite)

    def _assert_cleaned(self) -> None:
        self.assertEqual(len(self.staged), 1)
        self.assertEqual(self.staged[0].parent.parent, self.output.parent)
        self.assertFalse(self.staged[0].parent.exists())

    def test_preparation_preserves_source_timeline_and_original_rate_and_channels(self) -> None:
        result = self._prepare()
        command = self.commands[0]
        self.assertEqual(command[command.index("-map") + 1], "0:5")
        self.assertIn("-copyts", command)
        self.assertIn("-start_at_zero", command)
        self.assertIn("aresample=async=1:first_pts=0", command[command.index("-af") + 1])
        self.assertIn("apad=whole_dur=30.000000000", command[command.index("-af") + 1])
        self.assertEqual(command[command.index("-t") + 1], "30.000000000")
        self.assertNotIn("-ar", command)
        self.assertNotIn("-ac", command)
        self.assertNotIn("-ss", command)
        self.assertIn("-nostdin", command)
        self.assertTrue(all(command[index + 1] == "1" for index, item in enumerate(command) if item == "-threads"))
        self.assertEqual(result["event"], "media.prepare-playback.result")
        self.assertEqual(result["audioStreamIndex"], 5)
        self.assertEqual(result["sampleRateHz"], 48_000)
        self.assertEqual(result["channels"], 2)
        self.assertEqual(result["timeline"], "source")
        self.assertEqual(self.source.read_bytes(), b"original-media")
        self.assertEqual(self.output.read_bytes(), b"prepared-wav")
        self._assert_cleaned()

    def test_multiple_audio_tracks_require_explicit_selection_before_encoding(self) -> None:
        with self.assertRaises(PlaybackError) as raised:
            self._prepare(audio_stream_index=None)
        self.assertEqual(raised.exception.code, "audio_stream_required")
        self.assertEqual(self.commands, [])

    def test_unknown_duration_does_not_enable_unbounded_padding(self) -> None:
        self.source_probe["file"]["durationSeconds"] = None
        self._prepare()
        command = self.commands[0]
        self.assertNotIn("-t", command)
        self.assertNotIn("apad", command[command.index("-af") + 1])

    def test_encoder_failure_preserves_old_output_and_original_media(self) -> None:
        self.output.parent.mkdir()
        self.output.write_bytes(b"existing-cache")
        with self.assertRaises(PlaybackError) as raised:
            self._prepare(returncode=1, overwrite=True)
        self.assertEqual(raised.exception.code, "preparation_failed")
        self.assertEqual(self.output.read_bytes(), b"existing-cache")
        self.assertEqual(self.source.read_bytes(), b"original-media")
        self._assert_cleaned()

    def test_cancel_restores_signal_handlers_and_preserves_old_output(self) -> None:
        self.output.parent.mkdir()
        self.output.write_bytes(b"existing-cache")
        previous = signal.getsignal(signal.SIGTERM)
        with self.assertRaises(PlaybackCancelled):
            self._prepare(cancel=True, overwrite=True)
        self.assertIs(signal.getsignal(signal.SIGTERM), previous)
        self.assertEqual(self.output.read_bytes(), b"existing-cache")
        self._assert_cleaned()

    def test_missing_encoder_output_is_rejected(self) -> None:
        with self.assertRaises(PlaybackError) as raised:
            self._prepare(create_output=False)
        self.assertEqual(raised.exception.code, "preparation_failed")
        self.assertFalse(self.output.exists())
        self._assert_cleaned()

    def test_implicit_sample_rate_change_is_rejected_before_publish(self) -> None:
        with self.assertRaises(PlaybackError) as raised:
            self._prepare(output_sample_rate=16_000)
        self.assertEqual(raised.exception.code, "preparation_failed")
        self.assertFalse(self.output.exists())
        self._assert_cleaned()

    def test_parallel_writer_cannot_be_overwritten_without_flag(self) -> None:
        with self.assertRaises(PlaybackError) as raised:
            self._prepare(concurrent_output=True)
        self.assertEqual(raised.exception.code, "output_exists")
        self.assertEqual(self.output.read_bytes(), b"concurrent-cache")
        self._assert_cleaned()

    def test_existing_output_requires_explicit_overwrite(self) -> None:
        self.output.parent.mkdir()
        self.output.write_bytes(b"existing-cache")
        with self.assertRaises(PlaybackError) as raised:
            self._prepare()
        self.assertEqual(raised.exception.code, "output_exists")
        self.assertEqual(self.commands, [])

    def test_source_alias_and_non_audio_index_are_rejected(self) -> None:
        with self.assertRaises(PlaybackError) as alias:
            prepare_playback(self.source, output=self.source, overwrite=True)
        self.assertEqual(alias.exception.code, "invalid_output")
        with self.assertRaises(PlaybackError) as non_audio:
            self._prepare(audio_stream_index=0)
        self.assertEqual(non_audio.exception.code, "invalid_audio_stream")
        self.assertEqual(self.commands, [])

    def test_cli_routes_result_error_and_cancel_as_jsonl(self) -> None:
        arguments = ["media.prepare-playback", str(self.source), "--audio-stream-index", "5", "--output", str(self.output)]
        for behavior, status, event in (
            ({"event": "media.prepare-playback.result"}, 0, "media.prepare-playback.result"),
            (PlaybackError("test", "failure", self.source), 2, "media.prepare-playback.error"),
            (PlaybackCancelled(), 130, "media.prepare-playback.canceled"),
        ):
            with self.subTest(event=event):
                stream = io.StringIO()
                configuration = {"side_effect": behavior} if isinstance(behavior, Exception) else {"return_value": behavior}
                with contextlib.redirect_stdout(stream), patch("multi_asr_backend.__main__.prepare_playback", **configuration) as prepare:
                    self.assertEqual(main(arguments), status)
                self.assertEqual(prepare.call_args.kwargs["audio_stream_index"], 5)
                self.assertEqual(json.loads(stream.getvalue())["event"], event)


if __name__ == "__main__":
    unittest.main()
