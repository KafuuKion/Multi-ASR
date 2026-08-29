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

from multi_asr_backend.waveform import WaveformError, extract_waveform  # noqa: E402


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "FFmpeg is required")
class WaveformTests(unittest.TestCase):
    def test_extracts_fixed_normalized_samples(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "tone.wav"
            frames = [int(12_000 * math.sin(2 * math.pi * 220 * index / 8_000)) for index in range(8_000)]
            with wave.open(str(path), "wb") as output:
                output.setnchannels(1)
                output.setsampwidth(2)
                output.setframerate(8_000)
                output.writeframes(b"".join(struct.pack("<h", frame) for frame in frames))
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
        self.assertAlmostEqual(max(result["samples"]), 1.0, places=6)
        self.assertTrue(all(0.0 <= value <= 1.0 for value in result["samples"]))

    def test_rejects_invalid_sample_count(self) -> None:
        with self.assertRaises(WaveformError) as raised:
            extract_waveform("/tmp/missing.wav", sample_count=1)
        self.assertEqual(raised.exception.code, "invalid_sample_count")


if __name__ == "__main__":
    unittest.main()
