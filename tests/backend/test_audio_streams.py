from __future__ import annotations

import array
import io
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "backend" / "src"))

from multi_asr_backend.__main__ import _worker_command, build_parser  # noqa: E402
from multi_asr_backend.alignment import AlignmentError, run_alignment  # noqa: E402
from multi_asr_backend.media_probe import MediaProbeError, audio_timeline_filter, resolve_audio_stream  # noqa: E402
from multi_asr_backend.transcription import (  # noqa: E402
    TranscriptionError,
    _detect_pause_boundaries,
    _extract_selection,
    run_transcription,
)
from multi_asr_backend.waveform import WaveformError, extract_waveform  # noqa: E402


def multiple_stream_probe() -> dict:
    return {
        "file": {"audioStreamCount": 2, "videoStreamCount": 1, "durationSeconds": 30.0, "formatNames": ["matroska"]},
        "streams": [
            {"index": 0, "type": "video"},
            {"index": 1, "type": "subtitle"},
            {"index": 2, "type": "audio", "sampleRateHz": 16_000, "channels": 1, "startSeconds": 0.0},
            {"index": 5, "type": "audio", "sampleRateHz": 48_000, "channels": 2, "startSeconds": 3.0},
        ],
    }


class AudioStreamResolutionTests(unittest.TestCase):
    def test_multiple_tracks_require_selection_and_single_track_defaults(self) -> None:
        probe = multiple_stream_probe()
        with self.assertRaises(MediaProbeError) as raised:
            resolve_audio_stream(probe, "sample.mkv")
        self.assertEqual(raised.exception.code, "audio_stream_required")
        probe["streams"] = [probe["streams"][2]]
        self.assertEqual(resolve_audio_stream(probe, "sample.mkv")["index"], 2)

    def test_explicit_index_is_global_and_never_an_audio_ordinal(self) -> None:
        self.assertEqual(resolve_audio_stream(multiple_stream_probe(), "sample.mkv", 5)["index"], 5)
        for index in (0, 1, 3, 99, -1, True, 1.5, "2"):
            with self.subTest(index=index), self.assertRaises(MediaProbeError) as raised:
                resolve_audio_stream(multiple_stream_probe(), "sample.mkv", index)
            self.assertEqual(raised.exception.code, "invalid_audio_stream")

    def test_probe_must_provide_valid_audio_stream_metadata(self) -> None:
        for probe, code in (
            ({"streams": []}, "no_audio_stream"),
            ({"streams": [{"type": "video", "index": 0}]}, "no_audio_stream"),
            ({}, "ffprobe_invalid_output"),
            ({"streams": [{"type": "audio", "index": None}]}, "ffprobe_invalid_output"),
        ):
            with self.subTest(probe=probe), self.assertRaises(MediaProbeError) as raised:
                resolve_audio_stream(probe, "sample.mkv")
            self.assertEqual(raised.exception.code, code)

    def test_source_timeline_filter_keeps_initial_and_trailing_silence(self) -> None:
        self.assertEqual(audio_timeline_filter(10, 5), "asetpts=PTS-10.000000000/TB,aresample=async=1:first_pts=0,apad=whole_dur=5.000000000")
        self.assertNotIn("apad", audio_timeline_filter())


class AudioStreamRoutingTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.source = Path(self.temporary.name) / "multiple.mkv"
        self.source.touch()
        self.probe = multiple_stream_probe()

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def test_pause_detection_and_extraction_explicitly_map_same_global_stream(self) -> None:
        with (
            patch("multi_asr_backend.transcription.shutil.which", return_value="/mock/ffmpeg"),
            patch("multi_asr_backend.transcription.subprocess.run", return_value=SimpleNamespace(returncode=0, stderr="")) as run,
        ):
            _detect_pause_boundaries(self.source, 10, 15, 5)
            _extract_selection(self.source, self.source.with_suffix(".wav"), 10, 15, 5)
        for call in run.call_args_list:
            command = call.args[0]
            self.assertEqual(command[command.index("-map") + 1], "0:5")
            self.assertIn("-copyts", command)
            self.assertIn("-start_at_zero", command)
            self.assertIn(audio_timeline_filter(10, 5), command[command.index("-af") + 1])
            self.assertLess(command.index("-ss"), command.index("-i"))

    def test_transcription_default_and_explicit_selection_are_reported_and_used(self) -> None:
        result = SimpleNamespace(text="sample", language="English", chunks=[], finish_reason="stop", truncated=False)
        for requested, resolved in ((2, 2), (5, 5)):
            with (
                self.subTest(requested=requested),
                patch("multi_asr_backend.transcription.build_file_probe_result", return_value=self.probe),
                patch("multi_asr_backend.transcription._detect_pause_boundaries", return_value=[]) as pauses,
                patch("multi_asr_backend.transcription._resolve_model", return_value={"localPath": "/mock/model"}),
                patch("multi_asr_backend.transcription._extract_selection") as extract,
            ):
                events: list[dict] = []
                complete = run_transcription(self.source, audio_stream_index=requested, emit=events.append, transcriber=lambda *_args, **_kwargs: result)
                self.assertEqual(pauses.call_args.args[-1], resolved)
                self.assertEqual(extract.call_args.args[-1], resolved)
                self.assertEqual(events[0]["audioStreamIndex"], resolved)
                self.assertEqual(complete["audioStreamIndex"], resolved)

    def test_alignment_extracts_selected_track_and_preserves_source_timestamps(self) -> None:
        events: list[dict] = []
        with (
            patch("multi_asr_backend.alignment.build_file_probe_result", return_value=self.probe),
            patch("multi_asr_backend.alignment._resolve_aligner_model", return_value={"localPath": "/mock/aligner"}),
            patch("multi_asr_backend.alignment._extract_selection") as extract,
        ):
            complete = run_alignment(self.source, text="sample", language="English", start_seconds=10, end_seconds=15, audio_stream_index=5, emit=events.append, alignment_runner=lambda *_: [SimpleNamespace(text="sample", start_time=1, end_time=2)])
        self.assertEqual(extract.call_args.args[-1], 5)
        self.assertEqual(events[0]["audioStreamIndex"], 5)
        self.assertEqual(events[1]["startSeconds"], 11)
        self.assertEqual(complete["audioStreamIndex"], 5)

    def test_waveform_maps_selected_track_and_selected_time_window(self) -> None:
        values = array.array("f", [0.1, -0.3, 0.2, -0.4])
        if sys.byteorder != "little":
            values.byteswap()
        process = SimpleNamespace(stdout=io.BytesIO(values.tobytes()), stderr=io.BytesIO(), wait=lambda: 0)
        with (
            patch("multi_asr_backend.waveform.build_file_probe_result", return_value=self.probe),
            patch("multi_asr_backend.waveform.shutil.which", return_value="/mock/ffmpeg"),
            patch("multi_asr_backend.waveform.subprocess.Popen", return_value=process) as run,
        ):
            result = extract_waveform(self.source, audio_stream_index=5, start_seconds=10, end_seconds=15, sample_count=4)
        command = run.call_args.args[0]
        self.assertEqual(command[command.index("-map") + 1], "0:5")
        self.assertEqual(command[command.index("-af") + 1], audio_timeline_filter(10, 5))
        self.assertEqual(result["audioStreamIndex"], 5)
        self.assertEqual(result["startSeconds"], 10)
        self.assertEqual(result["endSeconds"], 15)

    def test_non_audio_selection_is_rejected_before_decoder_or_model(self) -> None:
        for module, function, kwargs, error_type in (
            ("transcription", run_transcription, {"emit": lambda _: None}, TranscriptionError),
            ("alignment", run_alignment, {"text": "sample", "language": "English", "emit": lambda _: None}, AlignmentError),
            ("waveform", extract_waveform, {}, WaveformError),
        ):
            with self.subTest(module=module), patch(f"multi_asr_backend.{module}.build_file_probe_result", return_value=self.probe):
                with self.assertRaises(error_type) as raised:
                    function(self.source, audio_stream_index=0, **kwargs)
                self.assertEqual(raised.exception.code, "invalid_audio_stream")

    def test_cli_uses_global_index_flag_and_forwards_to_transcription_worker(self) -> None:
        parser = build_parser()
        for command, rest in (
            ("transcription.start", []),
            ("_transcription.worker", ["--task-id", "task", "--working-directory", "/tmp/work"]),
            ("alignment.start", ["--text", "sample", "--language", "English"]),
            ("waveform.extract", []),
            ("media.prepare-playback", ["--output", "/tmp/playback.wav"]),
        ):
            with self.subTest(command=command):
                args = parser.parse_args([command, str(self.source), "--audio-stream-index", "5", *rest])
                self.assertEqual(args.audio_stream_index, 5)
        args = parser.parse_args(["transcription.start", str(self.source), "--audio-stream-index", "5"])
        command = _worker_command(args, "task", Path("/tmp/work"))
        self.assertEqual(command[command.index("--audio-stream-index") + 1], "5")


if __name__ == "__main__":
    unittest.main()
