from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "backend" / "src"))

from multi_asr_backend.alignment import AlignmentError, run_alignment  # noqa: E402
from multi_asr_backend.transcription import TranscriptionError, run_transcription  # noqa: E402
from multi_asr_backend.waveform import WaveformError, extract_waveform  # noqa: E402


class FiniteInputTests(unittest.TestCase):
    """Invalid numeric values must be rejected before loading or decoding."""

    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.source = Path(self.temporary.name) / "sample.wav"
        self.source.touch()
        self.probe = {"file": {"audioStreamCount": 1, "durationSeconds": 10.0}, "streams": [{"index": 0, "type": "audio"}]}

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def test_transcription_rejects_non_finite_ranges_before_decoding_or_loading(self) -> None:
        for field in ("start_seconds", "end_seconds", "chunk_seconds"):
            for value in (float("nan"), float("inf"), -float("inf")):
                with (
                    self.subTest(field=field, value=value),
                    patch("multi_asr_backend.transcription.build_file_probe_result", return_value=self.probe),
                    patch("multi_asr_backend.transcription._resolve_model") as load,
                    patch("multi_asr_backend.transcription._detect_pause_boundaries") as decode,
                ):
                    with self.assertRaises(TranscriptionError) as raised:
                        run_transcription(self.source, **{field: value}, emit=lambda _: None)
                    self.assertEqual(raised.exception.code, "invalid_chunk_size" if field == "chunk_seconds" else "invalid_range")
                    load.assert_not_called()
                    decode.assert_not_called()

    def test_alignment_uses_same_finite_range_validation(self) -> None:
        with (
            patch("multi_asr_backend.alignment.build_file_probe_result", return_value=self.probe),
            patch("multi_asr_backend.alignment._resolve_aligner_model") as load,
        ):
            with self.assertRaises(AlignmentError) as raised:
                run_alignment(self.source, text="sample", language="English", start_seconds=float("nan"), emit=lambda _: None)
            self.assertEqual(raised.exception.code, "invalid_range")
            load.assert_not_called()

    def test_waveform_rejects_non_finite_requested_times_before_ffmpeg(self) -> None:
        for field in ("start_seconds", "end_seconds"):
            for value in (float("nan"), float("inf"), -float("inf")):
                with (
                    self.subTest(field=field, value=value),
                    patch("multi_asr_backend.waveform.build_file_probe_result", return_value=self.probe),
                    patch("multi_asr_backend.waveform.subprocess.Popen") as decode,
                ):
                    with self.assertRaises(WaveformError) as raised:
                        extract_waveform(self.source, **{field: value})
                    self.assertEqual(raised.exception.code, "invalid_time_range")
                    decode.assert_not_called()


if __name__ == "__main__":
    unittest.main()
