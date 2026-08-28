from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
BACKEND_SRC = ROOT / "backend" / "src"
sys.path.insert(0, str(BACKEND_SRC))

from multi_asr_backend.transcription import (  # noqa: E402
    TranscriptionError,
    run_transcription,
)


class TranscriptionTests(unittest.TestCase):
    def test_transcription_emits_original_timeline_segments(self) -> None:
        events: list[dict] = []
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "sample.wav"
            source.touch()
            probe = {
                "file": {"audioStreamCount": 1, "durationSeconds": 30.0},
            }
            result = SimpleNamespace(
                text="hello world",
                language="English",
                chunks=[
                    {
                        "text": "hello world",
                        "start": 0.0,
                        "end": 5.0,
                        "chunk_index": 0,
                        "language": "English",
                        "finish_reason": "stop",
                        "truncated": False,
                    }
                ],
                finish_reason="stop",
                truncated=False,
            )

            def fake_transcriber(*_: object, **kwargs: object) -> object:
                callback = kwargs["on_progress"]
                callback(
                    {
                        "event": "chunk_completed",
                        "progress": 1.0,
                        "chunk_index": 1,
                        "total_chunks": 1,
                        "processed_audio_sec": 5.0,
                        "audio_duration_sec": 5.0,
                    }
                )
                return result

            with (
                patch("multi_asr_backend.transcription.build_file_probe_result", return_value=probe),
                patch(
                    "multi_asr_backend.transcription._resolve_model",
                    return_value={"localPath": "/model"},
                ),
                patch("multi_asr_backend.transcription._extract_selection"),
            ):
                complete = run_transcription(
                    source,
                    start_seconds=10.0,
                    end_seconds=15.0,
                    task_id="task-1",
                    emit=events.append,
                    transcriber=fake_transcriber,
                )

        self.assertEqual(
            [event["event"] for event in events],
            [
                "transcription.started",
                "transcription.progress",
                "transcription.segment",
                "transcription.complete",
            ],
        )
        self.assertEqual(events[2]["startSeconds"], 10.0)
        self.assertEqual(events[2]["endSeconds"], 15.0)
        self.assertEqual(complete["text"], "hello world")

    def test_invalid_range_fails_before_model_loading(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "sample.wav"
            source.touch()
            with patch(
                "multi_asr_backend.transcription.build_file_probe_result",
                return_value={"file": {"audioStreamCount": 1, "durationSeconds": 10.0}},
            ):
                with self.assertRaises(TranscriptionError) as raised:
                    run_transcription(
                        source,
                        start_seconds=8.0,
                        end_seconds=3.0,
                        emit=lambda _: None,
                    )

        self.assertEqual(raised.exception.code, "invalid_range")

    def test_ffmpeg_extracts_selected_audio(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "source.wav"
            output = Path(directory) / "selection.wav"
            subprocess.run(
                [
                    "ffmpeg",
                    "-v",
                    "error",
                    "-f",
                    "lavfi",
                    "-i",
                    "anullsrc=r=16000:cl=mono",
                    "-t",
                    "1",
                    "-y",
                    str(source),
                ],
                check=True,
            )
            from multi_asr_backend.transcription import _extract_selection

            _extract_selection(source, output, 0.2, 0.7)
            self.assertTrue(output.is_file())
            self.assertGreater(output.stat().st_size, 44)


if __name__ == "__main__":
    unittest.main()
