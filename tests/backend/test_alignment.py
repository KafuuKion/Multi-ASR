from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
BACKEND_SRC = ROOT / "backend" / "src"
sys.path.insert(0, str(BACKEND_SRC))

from multi_asr_backend.alignment import AlignmentError, run_alignment  # noqa: E402


class AlignmentTests(unittest.TestCase):
    def test_alignment_emits_words_on_original_timeline(self) -> None:
        events: list[dict] = []
        words = [
            SimpleNamespace(text="hello", start_time=0.1, end_time=0.5),
            SimpleNamespace(text="world", start_time=0.6, end_time=1.1),
        ]
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "sample.wav"
            source.touch()
            with (
                patch(
                    "multi_asr_backend.alignment.build_file_probe_result",
                    return_value={"file": {"audioStreamCount": 1, "durationSeconds": 30.0}, "streams": [{"index": 0, "type": "audio"}]},
                ),
                patch(
                    "multi_asr_backend.alignment._resolve_aligner_model",
                    return_value={"localPath": "/aligner"},
                ),
                patch("multi_asr_backend.alignment._extract_selection"),
            ):
                complete = run_alignment(
                    source,
                    text="hello world",
                    language="English",
                    start_seconds=10.0,
                    end_seconds=12.0,
                    task_id="align-1",
                    emit=events.append,
                    alignment_runner=lambda *_: words,
                )

        self.assertEqual(
            [event["event"] for event in events],
            ["alignment.started", "alignment.word", "alignment.word", "alignment.complete"],
        )
        self.assertEqual(events[1]["startSeconds"], 10.1)
        self.assertEqual(events[2]["endSeconds"], 11.1)
        self.assertEqual(complete["wordCount"], 2)

    def test_empty_text_fails_before_probe_or_model_loading(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "sample.wav"
            source.touch()
            with self.assertRaises(AlignmentError) as raised:
                run_alignment(
                    source,
                    text="   ",
                    language="English",
                    emit=lambda _: None,
                )

        self.assertEqual(raised.exception.code, "invalid_text")

    def test_invalid_range_returns_alignment_error(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "sample.wav"
            source.touch()
            with patch(
                "multi_asr_backend.alignment.build_file_probe_result",
                return_value={"file": {"audioStreamCount": 1, "durationSeconds": 10.0}, "streams": [{"index": 0, "type": "audio"}]},
            ):
                with self.assertRaises(AlignmentError) as raised:
                    run_alignment(
                        source,
                        text="hello",
                        language="English",
                        start_seconds=9.0,
                        end_seconds=4.0,
                        emit=lambda _: None,
                    )

        self.assertEqual(raised.exception.code, "invalid_range")


if __name__ == "__main__":
    unittest.main()
