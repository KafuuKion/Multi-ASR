from __future__ import annotations

import math
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import wave
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
BACKEND_SRC = ROOT / "backend" / "src"
sys.path.insert(0, str(BACKEND_SRC))

from multi_asr_backend.waveform import (  # noqa: E402
    WaveformError,
    extract_waveform,
    waveform_analysis_rate,
)


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "FFmpeg is required")
class WaveformTests(unittest.TestCase):
    def write_tone(self, path: Path, duration_seconds: float = 1) -> None:
        frame_count = int(8_000 * duration_seconds)
        frames = [
            int(12_000 * math.sin(2 * math.pi * 220 * index / 8_000))
            for index in range(frame_count)
        ]
        with wave.open(str(path), "wb") as output:
            output.setnchannels(1)
            output.setsampwidth(2)
            output.setframerate(8_000)
            output.writeframes(b"".join(struct.pack("<h", frame) for frame in frames))

    def test_extracts_fixed_normalized_samples(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "tone.wav"
            self.write_tone(path)
            with patch(
                "multi_asr_backend.waveform.subprocess.Popen",
                wraps=subprocess.Popen,
            ) as popen:
                result = extract_waveform(path, sample_count=40)

        command = popen.call_args.args[0]
        self.assertIn("-nostdin", command)
        self.assertIs(popen.call_args.kwargs["stdin"], subprocess.DEVNULL)
        self.assertEqual(result["event"], "waveform.result")
        self.assertEqual(len(result["samples"]), 40)
        self.assertGreater(result["peakAmplitude"], 0)
        self.assertAlmostEqual(max(result["samples"]), 1.0, places=6)
        self.assertTrue(all(0.0 <= value <= 1.0 for value in result["samples"]))

    def test_extracts_requested_time_window(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "tone.wav"
            self.write_tone(path, duration_seconds=2)
            with patch(
                "multi_asr_backend.waveform.subprocess.Popen",
                wraps=subprocess.Popen,
            ) as popen:
                result = extract_waveform(
                    path,
                    sample_count=80,
                    start_seconds=0.5,
                    end_seconds=1.5,
                )

        command = popen.call_args.args[0]
        self.assertEqual(result["startSeconds"], 0.5)
        self.assertEqual(result["endSeconds"], 1.5)
        self.assertEqual(result["sampleCount"], 80)
        self.assertEqual(len(result["samples"]), 80)
        self.assertEqual(command[command.index("-ss") + 1], "0.5")
        self.assertEqual(command[command.index("-t") + 1], "1.0")

    def test_short_overview_and_zoom_window_share_analysis_domain(self) -> None:
        self.assertEqual(waveform_analysis_rate(160, 4.773), 1_000)
        self.assertEqual(waveform_analysis_rate(1_600, 3.182), 1_000)


    def test_short_window_upsampling_has_no_synthetic_empty_bins(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "short-tone.wav"
            self.write_tone(path, duration_seconds=0.05)
            result = extract_waveform(path, sample_count=160)

        near_zero = sum(value <= 0.000001 for value in result["samples"])
        self.assertLess(near_zero, 24)
    def test_analysis_rate_scales_for_twelve_hour_overview(self) -> None:
        self.assertEqual(waveform_analysis_rate(32_768, 12 * 3_600), 20)
        self.assertLessEqual(20 * 12 * 3_600, 1_000_000)

    def test_rejects_invalid_sample_count(self) -> None:
        for sample_count in (1, 32_769):
            with self.subTest(sample_count=sample_count):
                with self.assertRaises(WaveformError) as raised:
                    extract_waveform("/tmp/missing.wav", sample_count=sample_count)
                self.assertEqual(raised.exception.code, "invalid_sample_count")


if __name__ == "__main__":
    unittest.main()
