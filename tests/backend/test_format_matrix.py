from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BACKEND_SRC = ROOT / "backend" / "src"
sys.path.insert(0, str(BACKEND_SRC))

from multi_asr_backend.media_probe import build_file_probe_result  # noqa: E402


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "FFmpeg is required")
class FormatMatrixTests(unittest.TestCase):
    def test_common_audio_and_video_containers_have_audio(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "source.wav"
            subprocess.run(
                [
                    "ffmpeg", "-v", "error", "-f", "lavfi",
                    "-i", "sine=frequency=440:sample_rate=16000:duration=0.25",
                    "-y", str(source),
                ],
                check=True,
            )
            targets = {
                "wav": ["-c:a", "pcm_s16le"],
                "aiff": ["-c:a", "pcm_s16be"],
                "flac": ["-c:a", "flac"],
                "mp3": ["-c:a", "libmp3lame"],
                "m4a": ["-c:a", "aac"],
                "ogg": ["-c:a", "libopus"],
            }
            for extension, codec in targets.items():
                output = root / f"sample.{extension}"
                subprocess.run(["ffmpeg", "-v", "error", "-i", str(source), *codec, "-y", str(output)], check=True)
                result = build_file_probe_result(output)
                self.assertEqual(result["file"]["audioStreamCount"], 1, extension)
                self.assertGreater(result["file"]["durationSeconds"], 0, extension)

            video = root / "sample.mp4"
            subprocess.run(
                [
                    "ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=c=black:s=16x16:r=10:d=0.25",
                    "-i", str(source), "-shortest", "-c:v", "mpeg4", "-c:a", "aac", "-y", str(video),
                ],
                check=True,
            )
            result = build_file_probe_result(video)
            self.assertEqual(result["file"]["audioStreamCount"], 1)
            self.assertEqual(result["file"]["videoStreamCount"], 1)


if __name__ == "__main__":
    unittest.main()
