"""Bounded fake-ffprobe lifetime checks; no media decoding or model imports."""

from __future__ import annotations

import io
import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from contextlib import contextmanager, redirect_stdout
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "backend" / "src"))

from multi_asr_backend.media_probe import (  # noqa: E402
    MediaProbeCancelled,
    MediaProbeError,
    build_file_probe_result,
    probe_file_with_cancellation,
)


class MediaProbeLifecycleTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory(prefix="multi-asr-probe-lifecycle-")
        self.root = Path(self.temporary.name)
        self.source = self.root / "source.wav"
        self.source.write_bytes(b"fake media")
        self.children: list[subprocess.Popen[str]] = []
        self.cancel_times: list[float] = []

    def tearDown(self) -> None:
        self.temporary.cleanup()

    @contextmanager
    def fake_probe(self, *, behavior: str = "hang", cancel: str | None = None):
        ready = self.root / f"ready-{len(self.children)}"
        script = self.root / "fake_ffprobe.py"
        script.write_text(
            "import json,signal,time\n"
            "from pathlib import Path\n"
            "signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
            "signal.alarm(3)\n"
            f"Path({str(ready)!r}).write_text('ready')\n"
            + (
                "print(json.dumps({'format': {'duration':'1.0'}, 'streams': []}),flush=True)\n"
                if behavior == "success" else
                "print('invalid JSON',flush=True)\n"
                if behavior == "invalid" else
                "time.sleep(2)\n"
            ),
            encoding="utf-8",
        )
        real_popen = subprocess.Popen
        timers: list[threading.Timer] = []
        created: list[subprocess.Popen[str]] = []

        def send_cancel() -> None:
            self.cancel_times.append(time.monotonic())
            os.kill(os.getpid(), signal.SIGTERM)

        def launch(command: list[str], **kwargs: object) -> subprocess.Popen[str]:
            child = real_popen([sys.executable, str(script), *command[1:]], **kwargs)
            self.children.append(child)
            created.append(child)
            deadline = time.monotonic() + 1
            while not ready.exists():
                if child.poll() is not None or time.monotonic() >= deadline:
                    raise AssertionError("The fake ffprobe did not become ready.")
                time.sleep(0.002)
            if cancel == "during_creation":
                send_cancel()
            elif cancel == "while_waiting":
                timer = threading.Timer(0.02, send_cancel)
                timers.append(timer)
                timer.start()
            return child

        try:
            with (
                patch("multi_asr_backend.media_probe.shutil.which", return_value=str(script)),
                patch("multi_asr_backend.media_probe.subprocess.Popen", side_effect=launch),
            ):
                yield
        finally:
            for timer in timers:
                timer.cancel()
                timer.join(timeout=0.2)
            for child in created:
                if child.poll() is None:
                    child.kill()
                    child.communicate(timeout=1)

    def assert_child_was_killed_and_reaped(self) -> None:
        child = self.children[-1]
        self.assertEqual(child.returncode, -signal.SIGKILL)
        with self.assertRaises(ChildProcessError):
            os.waitpid(child.pid, os.WNOHANG)

    def test_term_kills_and_reaps_ffprobe_that_ignores_term(self) -> None:
        previous_handler = signal.getsignal(signal.SIGTERM)
        with self.fake_probe(cancel="while_waiting"):
            with self.assertRaises(MediaProbeCancelled):
                probe_file_with_cancellation(self.source, timeout_seconds=1)
            self.assert_child_was_killed_and_reaped()
            self.assertLess(time.monotonic() - self.cancel_times[-1], 0.45)
        self.assertEqual(signal.getsignal(signal.SIGTERM), previous_handler)

    def test_term_before_popen_returns_still_cleans_new_child(self) -> None:
        previous_handler = signal.getsignal(signal.SIGTERM)
        with self.fake_probe(cancel="during_creation"):
            with self.assertRaises(MediaProbeCancelled):
                probe_file_with_cancellation(self.source, timeout_seconds=1)
            self.assert_child_was_killed_and_reaped()
        self.assertEqual(signal.getsignal(signal.SIGTERM), previous_handler)

    def test_inner_timeout_kills_and_reaps_ffprobe(self) -> None:
        with self.fake_probe():
            with self.assertRaises(MediaProbeError) as raised:
                build_file_probe_result(self.source, timeout_seconds=0.03)
            self.assertEqual(raised.exception.code, "ffprobe_timeout")
            self.assert_child_was_killed_and_reaped()

    def test_standalone_restores_previous_handler_after_success_and_failure(self) -> None:
        original = signal.getsignal(signal.SIGTERM)

        def previous(_signum: int, _frame: object) -> None:
            raise AssertionError("The standalone command must own its own cancellation.")

        signal.signal(signal.SIGTERM, previous)
        try:
            with self.fake_probe(behavior="success"):
                self.assertEqual(probe_file_with_cancellation(self.source)["event"], "file.probe.result")
            self.assertIs(signal.getsignal(signal.SIGTERM), previous)
            with self.fake_probe(behavior="invalid"):
                with self.assertRaises(MediaProbeError) as raised:
                    probe_file_with_cancellation(self.source)
                self.assertEqual(raised.exception.code, "ffprobe_invalid_output")
            self.assertIs(signal.getsignal(signal.SIGTERM), previous)
            with self.fake_probe():
                with self.assertRaises(MediaProbeError):
                    probe_file_with_cancellation(self.source, timeout_seconds=0.03)
            self.assertIs(signal.getsignal(signal.SIGTERM), previous)
        finally:
            signal.signal(signal.SIGTERM, original)

    def test_nested_probe_preserves_outer_cancellation_exception_and_handler(self) -> None:
        class OuterCancellation(BaseException):
            pass

        cancellation = OuterCancellation()
        original = signal.getsignal(signal.SIGTERM)

        def outer_cancel(_signum: int, _frame: object) -> None:
            raise cancellation

        signal.signal(signal.SIGTERM, outer_cancel)
        try:
            with self.fake_probe(cancel="while_waiting"):
                with self.assertRaises(OuterCancellation) as raised:
                    build_file_probe_result(self.source, timeout_seconds=1)
                self.assertIs(raised.exception, cancellation)
                self.assert_child_was_killed_and_reaped()
            self.assertIs(signal.getsignal(signal.SIGTERM), outer_cancel)
        finally:
            signal.signal(signal.SIGTERM, original)

    def test_file_probe_entry_reports_cancellation_after_child_cleanup(self) -> None:
        from multi_asr_backend.__main__ import main

        output = io.StringIO()
        with self.fake_probe(cancel="while_waiting"), redirect_stdout(output):
            status = main(["file.probe", str(self.source)])
            self.assert_child_was_killed_and_reaped()
        self.assertEqual(status, 130)
        event = json.loads(output.getvalue())
        self.assertEqual(event["event"], "file.probe.canceled")
        self.assertEqual(event["reason"], "user")


if __name__ == "__main__":
    unittest.main()
