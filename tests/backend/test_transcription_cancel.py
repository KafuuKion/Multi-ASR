from __future__ import annotations

import io
import json
import signal
import sys
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
BACKEND_SRC = ROOT / "backend" / "src"
sys.path.insert(0, str(BACKEND_SRC))

from multi_asr_backend.__main__ import main  # noqa: E402


class TranscriptionCancellationTests(unittest.TestCase):
    def test_sigterm_emits_canceled_event_and_exit_130(self) -> None:
        output = io.StringIO()
        previous_handler = signal.getsignal(signal.SIGTERM)

        def request_sigterm(*_: object, **__: object) -> None:
            signal.raise_signal(signal.SIGTERM)

        with (
            patch("multi_asr_backend.__main__.run_transcription", side_effect=request_sigterm),
            redirect_stdout(output),
        ):
            status = main(["transcription.start", "/tmp/cancel.wav"])

        event = json.loads(output.getvalue())
        self.assertEqual(status, 130)
        self.assertEqual(event["event"], "transcription.canceled")
        self.assertEqual(event["reason"], "user")
        self.assertEqual(event["sourcePath"], str(Path("/tmp/cancel.wav").resolve()))
        self.assertEqual(signal.getsignal(signal.SIGTERM), previous_handler)


if __name__ == "__main__":
    unittest.main()
