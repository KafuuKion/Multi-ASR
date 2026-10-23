from __future__ import annotations

import io
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
BACKEND_SRC = ROOT / "backend" / "src"
sys.path.insert(0, str(BACKEND_SRC))

from multi_asr_backend.__main__ import _kill_worker_group, main  # noqa: E402


class FakeWorker:
    def __init__(self) -> None:
        self.killed = False
        self.pid = 12345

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
            patch("multi_asr_backend.__main__.os.killpg", side_effect=lambda *_: worker.kill()) as kill_group,
            redirect_stdout(output),
        ):
            status = main(["transcription.start", "/tmp/cancel.wav"])

        event = json.loads(output.getvalue())
        self.assertEqual(status, 130)
        self.assertTrue(worker.killed)
        kill_group.assert_called_with(worker.pid, signal.SIGKILL)
        self.assertEqual(event["event"], "transcription.canceled")
        self.assertEqual(event["reason"], "user")
        self.assertEqual(event["sourcePath"], str(Path("/tmp/cancel.wav").resolve()))
        self.assertEqual(signal.getsignal(signal.SIGTERM), previous_handler)

    def test_exited_process_group_is_safe_to_clean(self) -> None:
        with patch("multi_asr_backend.__main__.os.killpg", side_effect=ProcessLookupError):
            _kill_worker_group(12345)

    def test_sigterm_during_launch_still_cleans_new_worker(self) -> None:
        output = io.StringIO()
        worker = FakeWorker()

        def launch(*_args: object, **kwargs: object) -> FakeWorker:
            self.assertIs(kwargs.get("start_new_session"), True)
            signal.raise_signal(signal.SIGTERM)
            return worker

        with (
            patch("multi_asr_backend.__main__.subprocess.Popen", side_effect=launch),
            patch("multi_asr_backend.__main__.os.killpg", side_effect=lambda *_: worker.kill()),
            redirect_stdout(output),
        ):
            status = main(["transcription.start", "/tmp/cancel.wav"])

        self.assertEqual(status, 130)
        self.assertTrue(worker.killed)
        self.assertEqual(json.loads(output.getvalue())["event"], "transcription.canceled")

    def _assert_descendant_stops(self, *, cancel: bool) -> None:
        # Every worker sleeper has a five-second deadline; the supervisor also
        # has a hard timeout, and the test cleans its private group on failure.
        with tempfile.TemporaryDirectory(prefix="multi-asr-cancel-test-") as directory:
            root = Path(directory)
            heartbeat = root / "heartbeat"
            worker_pid_file = root / "worker.pid"
            cleanup_started_file = root / "cleanup-started"
            descendant = (
                "import pathlib,time; "
                f"p=pathlib.Path({str(heartbeat)!r}); "
                "deadline=time.monotonic()+5; count=0; "
                "\nwhile time.monotonic()<deadline:\n"
                " count+=1; p.write_text(str(count)); time.sleep(0.01)\n"
            )
            worker_script = (
                "import os,pathlib,signal,subprocess,sys,time; "
                f"pathlib.Path({str(worker_pid_file)!r}).write_text(str(os.getpid())); "
                f"child=subprocess.Popen([sys.executable,'-c',{descendant!r}]); "
                f"heartbeat=pathlib.Path({str(heartbeat)!r}); deadline=time.monotonic()+2; "
                "\nwhile not heartbeat.exists() and time.monotonic()<deadline: time.sleep(0.01)\n"
                f"pathlib.Path({str(cleanup_started_file)!r}).write_text(str(time.monotonic()))\n"
                + (
                    "os.kill(os.getppid(),signal.SIGTERM); time.sleep(5)\n"
                    if cancel else "sys.exit(0)\n"
                )
            )
            supervisor = (
                "import sys; from unittest.mock import patch; "
                "from multi_asr_backend.__main__ import main; "
                f"command=[sys.executable,'-c',{worker_script!r}]; "
                "\nwith patch('multi_asr_backend.__main__._worker_command',return_value=command):\n"
                " sys.exit(main(['transcription.start','/tmp/cancel.wav']))\n"
            )
            environment = dict(os.environ, PYTHONPATH=str(BACKEND_SRC))
            unrelated = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(10)"])
            try:
                completed = subprocess.run(
                    [sys.executable, "-c", supervisor],
                    capture_output=True,
                    text=True,
                    env=environment,
                    timeout=4,
                    start_new_session=True,
                )
                self.assertEqual(completed.returncode, 130 if cancel else 0, completed.stderr)
                if cancel:
                    self.assertEqual(json.loads(completed.stdout)["event"], "transcription.canceled")
                self.assertTrue(heartbeat.exists())
                after_exit = heartbeat.read_text()
                time.sleep(0.05)
                self.assertEqual(heartbeat.read_text(), after_exit)
                self.assertIsNone(unrelated.poll(), "A separate task must remain running.")
                # Keep the cleanup deadline independent of interpreter startup
                # and import scheduling on a busy machine.
                self.assertLess(time.monotonic() - float(cleanup_started_file.read_text()), 2.0)
            finally:
                if worker_pid_file.exists():
                    _kill_worker_group(int(worker_pid_file.read_text()))
                unrelated.kill()
                unrelated.wait(timeout=1)

    def test_real_supervisor_cancels_worker_and_descendant_only(self) -> None:
        self._assert_descendant_stops(cancel=True)

    def test_completed_worker_does_not_leave_descendant_running(self) -> None:
        self._assert_descendant_stops(cancel=False)


if __name__ == "__main__":
    unittest.main()
