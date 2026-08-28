from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import wave
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BACKEND_SRC = ROOT / "backend" / "src"
sys.path.insert(0, str(BACKEND_SRC))

from multi_asr_backend.media_probe import build_file_probe_result  # noqa: E402


def _write_test_wav(path: Path) -> None:
    with wave.open(str(path), "wb") as output:
        output.setnchannels(1)
        output.setsampwidth(2)
        output.setframerate(8_000)
        output.writeframes(b"\x00\x00" * 800)


def _backend_environment() -> dict[str, str]:
    environment = os.environ.copy()
    environment["PYTHONPATH"] = str(BACKEND_SRC)
    return environment


@unittest.skipUnless(shutil.which("ffprobe"), "ffprobe is required")
class MediaProbeTests(unittest.TestCase):
    def test_probe_wav_returns_audio_metadata(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "普通话 sample.wav"
            _write_test_wav(path)

            result = build_file_probe_result(path)

        self.assertEqual(result["protocolVersion"], 1)
        self.assertEqual(result["event"], "file.probe.result")
        self.assertEqual(result["file"]["mediaType"], "audio")
        self.assertEqual(result["file"]["audioStreamCount"], 1)
        self.assertEqual(result["file"]["videoStreamCount"], 0)
        self.assertAlmostEqual(result["file"]["durationSeconds"], 0.1, places=3)
        self.assertEqual(result["streams"][0]["sampleRateHz"], 8_000)
        self.assertEqual(result["streams"][0]["channels"], 1)

    @unittest.skipUnless(shutil.which("ffmpeg"), "ffmpeg is required")
    def test_probe_mp4_returns_video_and_audio_streams(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "video-with-audio.mp4"
            subprocess.run(
                [
                    shutil.which("ffmpeg") or "ffmpeg",
                    "-v",
                    "error",
                    "-f",
                    "lavfi",
                    "-i",
                    "color=c=black:s=16x16:r=10:d=0.2",
                    "-f",
                    "lavfi",
                    "-i",
                    "anullsrc=r=8000:cl=mono",
                    "-t",
                    "0.2",
                    "-c:v",
                    "mpeg4",
                    "-c:a",
                    "aac",
                    "-y",
                    str(path),
                ],
                check=True,
                capture_output=True,
                text=True,
            )

            result = build_file_probe_result(path)

        self.assertEqual(result["file"]["mediaType"], "video")
        self.assertEqual(result["file"]["audioStreamCount"], 1)
        self.assertEqual(result["file"]["videoStreamCount"], 1)
        self.assertEqual(
            {stream["type"] for stream in result["streams"]},
            {"audio", "video"},
        )

    def test_module_outputs_one_json_line_for_wav(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "sample.wav"
            _write_test_wav(path)
            completed = subprocess.run(
                [sys.executable, "-m", "multi_asr_backend", "file.probe", str(path)],
                cwd=ROOT,
                env=_backend_environment(),
                check=True,
                capture_output=True,
                text=True,
            )

        lines = completed.stdout.splitlines()
        self.assertEqual(len(lines), 1)
        self.assertEqual(json.loads(lines[0])["event"], "file.probe.result")
        self.assertEqual(completed.stderr, "")

    def test_missing_file_returns_structured_error(self) -> None:
        missing_path = ROOT / "data" / "private" / "missing.wav"
        completed = subprocess.run(
            [sys.executable, "-m", "multi_asr_backend", "file.probe", str(missing_path)],
            cwd=ROOT,
            env=_backend_environment(),
            check=False,
            capture_output=True,
            text=True,
        )

        self.assertEqual(completed.returncode, 2)
        lines = completed.stdout.splitlines()
        self.assertEqual(len(lines), 1)
        payload = json.loads(lines[0])
        self.assertEqual(payload["event"], "file.probe.error")
        self.assertEqual(payload["error"]["code"], "file_not_found")
        self.assertEqual(completed.stderr, "")


if __name__ == "__main__":
    unittest.main()
