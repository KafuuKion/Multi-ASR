"""Waveform process lifetime checks without FFmpeg, media decoding, or models."""

from __future__ import annotations

import contextlib
import io
import json
import os
from pathlib import Path
import signal
import struct
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "backend" / "src"))

from multi_asr_backend.cli import CLICancelled, main as cli_main  # noqa: E402
from multi_asr_backend.waveform import WaveformError, extract_waveform  # noqa: E402


PROBE = {
    "file": {"durationSeconds": 1.0, "audioStreamCount": 1},
    "streams": [{"index": 4, "type": "audio"}],
}


class FailingRead(io.BytesIO):
    def __init__(self, error: BaseException) -> None:
        super().__init__()
        self.error = error
        self.failed = False

    def read(self, size: int = -1) -> bytes:
        if not self.failed:
            self.failed = True
            raise self.error
        return super().read(size)


class FakeProcess:
    def __init__(self, *, stdout=None, stderr=None, status: int = 0, wait_error: BaseException | None = None) -> None:
        self.stdout = stdout if stdout is not None else io.BytesIO(struct.pack("<f", 0.5))
        self.stderr = stderr if stderr is not None else io.BytesIO()
        self.status = status
        self.wait_error = wait_error
        self.killed = False
        self.wait_calls = 0

    def kill(self) -> None:
        self.killed = True

    def wait(self) -> int:
        self.wait_calls += 1
        if self.wait_error is not None:
            error, self.wait_error = self.wait_error, None
            raise error
        return -9 if self.killed else self.status


class TriggerRead:
    def __init__(self, stream, action) -> None:
        self.stream = stream
        self.action = action
        self.triggered = False

    def read(self, size: int = -1) -> bytes:
        if not self.triggered:
            self.triggered = True
            # The writer flushes this marker only after its descendant is ready.
            self.stream.read(4)
            self.action()
        return self.stream.read(size)

    def close(self) -> None:
        self.stream.close()

    @property
    def closed(self) -> bool:
        return self.stream.closed


class WaveformCancellationTests(unittest.TestCase):
    def run_fake(self, process) -> dict:
        with (
            patch("multi_asr_backend.waveform.build_file_probe_result", return_value=PROBE),
            patch("multi_asr_backend.waveform.shutil.which", return_value="/mock/ffmpeg"),
            patch("multi_asr_backend.waveform.subprocess.Popen", return_value=process) as launch,
        ):
            result = extract_waveform("/mock/source", sample_count=4, audio_stream_index=4)
        self.assertTrue(launch.call_args.kwargs["start_new_session"])
        return result

    def test_success_keeps_simple_process_doubles_compatible(self) -> None:
        process = SimpleNamespace(stdout=io.BytesIO(struct.pack("<f", 0.5)), stderr=io.BytesIO(), wait=lambda: 0)
        result = self.run_fake(process)
        self.assertEqual(result["event"], "waveform.result")
        self.assertTrue(process.stdout.closed)
        self.assertTrue(process.stderr.closed)

    def test_read_errors_and_base_cancellation_always_stop_and_wait(self) -> None:
        for error in (OSError("read failed"), CLICancelled(), KeyboardInterrupt()):
            with self.subTest(error=type(error).__name__):
                process = FakeProcess(stdout=FailingRead(error))
                original_handlers = {sig: signal.getsignal(sig) for sig in (signal.SIGTERM, signal.SIGINT)}
                with self.assertRaises(type(error)):
                    self.run_fake(process)
                self.assertTrue(process.killed)
                self.assertGreaterEqual(process.wait_calls, 1)
                self.assertTrue(process.stdout.closed)
                self.assertTrue(process.stderr.closed)
                for sig, handler in original_handlers.items():
                    self.assertEqual(signal.getsignal(sig), handler)

    def test_wait_interruption_still_cleans_up_and_waits_again(self) -> None:
        process = FakeProcess(wait_error=KeyboardInterrupt())
        with self.assertRaises(KeyboardInterrupt):
            self.run_fake(process)
        self.assertTrue(process.killed)
        self.assertEqual(process.wait_calls, 2)
        self.assertTrue(process.stdout.closed)
        self.assertTrue(process.stderr.closed)

    def test_stderr_read_failure_stops_the_child_and_preserves_the_error(self) -> None:
        process = FakeProcess(stderr=FailingRead(OSError("stderr failed")))
        with self.assertRaisesRegex(OSError, "stderr failed"):
            self.run_fake(process)
        self.assertTrue(process.killed)
        self.assertTrue(process.stdout.closed)
        self.assertTrue(process.stderr.closed)

    def test_diagnostics_are_drained_with_bounded_memory(self) -> None:
        process = FakeProcess(stderr=io.BytesIO(b"x" * 262_144), status=2)
        with self.assertRaises(WaveformError) as raised:
            self.run_fake(process)
        self.assertEqual(raised.exception.code, "ffmpeg_failed")
        self.assertEqual(len(raised.exception.message), 65_536)
        self.assertFalse(process.killed)
        self.assertTrue(process.stderr.closed)

    def test_launch_time_signal_is_delivered_after_child_can_be_cleaned_up(self) -> None:
        process = FakeProcess()
        original = signal.getsignal(signal.SIGTERM)

        def cli_cancel(_signum, _frame):
            raise CLICancelled()

        def launch(*_args, **kwargs):
            self.assertTrue(kwargs["start_new_session"])
            signal.raise_signal(signal.SIGTERM)
            return process

        signal.signal(signal.SIGTERM, cli_cancel)
        try:
            with (
                patch("multi_asr_backend.waveform.build_file_probe_result", return_value=PROBE),
                patch("multi_asr_backend.waveform.shutil.which", return_value="/mock/ffmpeg"),
                patch("multi_asr_backend.waveform.subprocess.Popen", side_effect=launch),
                self.assertRaises(CLICancelled),
            ):
                extract_waveform("/mock/source", sample_count=4, audio_stream_index=4)
            self.assertTrue(process.killed)
            self.assertGreaterEqual(process.wait_calls, 1)
            self.assertEqual(signal.getsignal(signal.SIGTERM), cli_cancel)
        finally:
            signal.signal(signal.SIGTERM, original)

    def test_cli_sigterm_stops_the_private_child_and_descendant_only(self) -> None:
        self.assert_private_group_is_cleaned_up(use_cli_signal=True)

    def test_read_failure_stops_the_private_child_and_descendant_only(self) -> None:
        self.assert_private_group_is_cleaned_up(use_cli_signal=False)

    def assert_private_group_is_cleaned_up(self, *, use_cli_signal: bool) -> None:
        real_popen = subprocess.Popen
        with tempfile.TemporaryDirectory(prefix="multi-asr-waveform-cancel-") as directory:
            heartbeat = Path(directory) / "heartbeat"
            descendant = (
                "import pathlib,time; "
                f"path=pathlib.Path({str(heartbeat)!r}); deadline=time.monotonic()+3; "
                "\nwhile time.monotonic()<deadline:\n"
                " path.write_text(str(time.monotonic())); time.sleep(0.01)\n"
            )
            producer = (
                "import pathlib,struct,subprocess,sys,time; "
                f"child=subprocess.Popen([sys.executable,'-c',{descendant!r}]); "
                f"heartbeat=pathlib.Path({str(heartbeat)!r}); deadline=time.monotonic()+1; "
                "\nwhile not heartbeat.exists() and time.monotonic()<deadline: time.sleep(0.01)\n"
                "sys.stdout.buffer.write(struct.pack('<f',0.5)); sys.stdout.buffer.flush(); time.sleep(3)\n"
            )
            active: list[subprocess.Popen] = []

            def interrupt_read():
                if use_cli_signal:
                    signal.raise_signal(signal.SIGTERM)
                else:
                    raise OSError("mock pipe failure")

            def launch(_command, **kwargs):
                self.assertTrue(kwargs["start_new_session"])
                process = real_popen([sys.executable, "-c", producer], **kwargs)
                active.append(process)
                process.stdout = TriggerRead(process.stdout, interrupt_read)
                return process

            unrelated = real_popen([sys.executable, "-c", "import time; time.sleep(3)"])
            started = time.monotonic()
            try:
                with (
                    patch("multi_asr_backend.waveform.build_file_probe_result", return_value=PROBE),
                    patch("multi_asr_backend.waveform.shutil.which", return_value="/mock/ffmpeg"),
                    patch("multi_asr_backend.waveform.subprocess.Popen", side_effect=launch),
                ):
                    if use_cli_signal:
                        output = io.StringIO()

                        def dispatch(_arguments):
                            extract_waveform("/mock/source", sample_count=4, audio_stream_index=4)
                            return 0

                        with contextlib.redirect_stdout(output):
                            status = cli_main(["waveform", "/mock/source"], dispatcher=dispatch)
                        self.assertEqual(status, 130)
                        self.assertEqual(json.loads(output.getvalue())["event"], "cli.canceled")
                    else:
                        with self.assertRaisesRegex(OSError, "mock pipe failure"):
                            extract_waveform("/mock/source", sample_count=4, audio_stream_index=4)
                self.assertTrue(heartbeat.exists())
                value = heartbeat.read_text()
                time.sleep(0.05)
                self.assertEqual(heartbeat.read_text(), value)
                self.assertIsNone(unrelated.poll(), "Other tasks must remain running")
                self.assertIsNotNone(active[0].poll())
                self.assertTrue(active[0].stdout.closed)
                self.assertTrue(active[0].stderr.closed)
                self.assertLess(time.monotonic() - started, 2)
            finally:
                for process in active:
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    process.wait(timeout=1)
                unrelated.kill()
                unrelated.wait(timeout=1)


if __name__ == "__main__":
    unittest.main()
