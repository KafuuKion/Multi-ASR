from __future__ import annotations

import io
import json
import os
import signal
import sys
import threading
import time
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
BACKEND_SRC = ROOT / "backend" / "src"
sys.path.insert(0, str(BACKEND_SRC))

from multi_asr_backend.__main__ import _run_supervised_transcription, main  # noqa: E402


class FakeWorker:
    def __init__(self) -> None:
        self.killed = False

    def poll(self) -> int | None:
        return -9 if self.killed else None

    def kill(self) -> None:
        self.killed = True

    def wait(self) -> int:
        if self.killed:
            return -9
        signal.raise_signal(signal.SIGTERM)
        return -9


class TranscriptionCancellationTests(unittest.TestCase):
    def test_sigterm_kills_worker_emits_canceled_event_and_exits_130(self) -> None:
        output = io.StringIO()
        previous_handler = signal.getsignal(signal.SIGTERM)
        worker = FakeWorker()

        with (
            patch("multi_asr_backend.__main__.subprocess.Popen", return_value=worker),
            redirect_stdout(output),
        ):
            status = main(["transcription.start", "/tmp/cancel.wav"])

        event = json.loads(output.getvalue())
        self.assertEqual(status, 130)
        self.assertTrue(worker.killed)
        self.assertEqual(event["event"], "transcription.canceled")
        self.assertEqual(event["reason"], "user")
        self.assertEqual(event["sourcePath"], str(Path("/tmp/cancel.wav").resolve()))
        self.assertEqual(signal.getsignal(signal.SIGTERM), previous_handler)

    def test_real_supervisor_stops_sleeping_worker_promptly(self) -> None:
        args = SimpleNamespace(
            path="/tmp/cancel.wav",
            model_id="model",
            start_seconds=0.0,
            end_seconds=1.0,
            language=None,
            chunk_seconds=120.0,
        )
        sleeper = [sys.executable, "-c", "import time; time.sleep(30)"]
        timer = threading.Timer(0.1, os.kill, args=(os.getpid(), signal.SIGTERM))
        output = io.StringIO()
        started_at = time.monotonic()
        timer.start()
        try:
            with (
                patch("multi_asr_backend.__main__._worker_command", return_value=sleeper),
                redirect_stdout(output),
            ):
                status = _run_supervised_transcription(args)
        finally:
            timer.cancel()

        event = json.loads(output.getvalue())
        self.assertEqual(status, 130)
        self.assertEqual(event["event"], "transcription.canceled")
        self.assertLess(time.monotonic() - started_at, 2.0)


if __name__ == "__main__":
    unittest.main()
