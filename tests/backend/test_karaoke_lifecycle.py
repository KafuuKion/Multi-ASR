"""Own tiny fake render children throughout preflight, launch and cancellation."""
from __future__ import annotations

from contextlib import contextmanager
import errno
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from multi_asr_backend.karaoke import KaraokeCancelled, KaraokeError, render_karaoke_video, write_karaoke_export
from multi_asr_backend.output_transactions import publish_file


class KaraokeChildLifecycleTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory(prefix="multi-asr-karaoke-child-")
        self.root = Path(self.temporary.name)
        self.input = self.root / "input.json"
        self.input.write_text(json.dumps({"lines": []}), encoding="utf-8")
        self.media = self.root / "reference.mp4"
        self.media.write_bytes(b"not decoded")
        self.output = self.root / "result.mp4"
        self.output.write_bytes(b"previous complete video")
        self.children: list[subprocess.Popen[str]] = []

    def tearDown(self) -> None:
        self.temporary.cleanup()

    @contextmanager
    def fake_children(self, *, phase: str, cancel: str | None = None, signum: int = signal.SIGTERM):
        real_popen = subprocess.Popen
        timers: list[threading.Timer] = []
        previous = {sig: signal.getsignal(sig) for sig in (signal.SIGTERM, signal.SIGINT)}
        def launch(command: list[str], **kwargs) -> subprocess.Popen[str]:
            is_preflight = "-filters" in command
            kind = "preflight" if is_preflight else "render"
            ready = self.root / f"ready-{len(self.children)}"
            script = self.root / f"child-{len(self.children)}.py"
            script.write_text(
                "import signal,time\nfrom pathlib import Path\n"
                "signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
                "signal.signal(signal.SIGINT, signal.SIG_IGN)\n"
                "signal.alarm(3)\n"
                f"Path({str(ready)!r}).write_text('ready')\n"
                + ("print(' TSC ass fake',flush=True)\n" if is_preflight and phase != "preflight" else "time.sleep(2)\n"),
                encoding="utf-8",
            )
            child = real_popen([sys.executable, str(script)], **kwargs)
            self.children.append(child)
            deadline = time.monotonic() + 1
            while not ready.exists():
                if child.poll() is not None or time.monotonic() >= deadline:
                    raise AssertionError("Fake renderer did not become ready")
                time.sleep(0.002)
            if kind == phase and cancel == "creation":
                os.kill(os.getpid(), signum)
            elif kind == phase and cancel == "waiting":
                timer = threading.Timer(0.02, lambda: os.kill(os.getpid(), signum))
                timers.append(timer)
                timer.start()
            return child
        try:
            with patch("multi_asr_backend.karaoke.shutil.which", return_value="/fake/ffmpeg"), patch("multi_asr_backend.karaoke.subprocess.Popen", side_effect=launch):
                yield
                self.assertEqual({sig: signal.getsignal(sig) for sig in previous}, previous)
        finally:
            for timer in timers:
                timer.cancel()
                timer.join(timeout=0.2)
            for child in self.children:
                if child.poll() is None:
                    child.kill()
                    child.communicate(timeout=1)

    def assert_canceled_child_is_reaped(self) -> None:
        child = self.children[-1]
        self.assertEqual(child.returncode, -signal.SIGKILL)
        with self.assertRaises(ChildProcessError):
            os.waitpid(child.pid, os.WNOHANG)
        self.assertEqual(self.output.read_bytes(), b"previous complete video")
        self.assertFalse(list(self.root.glob(".multi-asr-karaoke-*")))

    def render(self) -> dict:
        return render_karaoke_video(self.input, media=self.media, output=self.output, overwrite=True)

    def test_cancel_before_render_popen_returns_reaps_child(self) -> None:
        for signum in (signal.SIGTERM, signal.SIGINT):
            with self.subTest(signal=signum), self.fake_children(phase="render", cancel="creation", signum=signum):
                with self.assertRaises(KaraokeCancelled):
                    self.render()
                self.assert_canceled_child_is_reaped()

    def test_cancel_before_preflight_popen_returns_reaps_child(self) -> None:
        with self.fake_children(phase="preflight", cancel="creation"):
            with self.assertRaises(KaraokeCancelled):
                self.render()
            self.assert_canceled_child_is_reaped()

    def test_cancel_while_render_child_ignores_term_reaps_child(self) -> None:
        with self.fake_children(phase="render", cancel="waiting"):
            with self.assertRaises(KaraokeCancelled):
                self.render()
            self.assert_canceled_child_is_reaped()

    def test_preflight_timeout_reaps_child_and_keeps_previous_output(self) -> None:
        with self.fake_children(phase="preflight"), patch("multi_asr_backend.karaoke.KARAOKE_PREFLIGHT_TIMEOUT_SECONDS", 0.03):
            with self.assertRaises(KaraokeError) as raised:
                self.render()
            self.assertEqual(raised.exception.code, "render_failed")
            self.assertIn("timed out", raised.exception.message)
            self.assert_canceled_child_is_reaped()

    def test_preflight_launch_failure_is_structured_and_restores_handlers(self) -> None:
        previous = {sig: signal.getsignal(sig) for sig in (signal.SIGTERM, signal.SIGINT)}
        with patch("multi_asr_backend.karaoke.shutil.which", return_value="/fake/ffmpeg"), patch("multi_asr_backend.karaoke.subprocess.Popen", side_effect=OSError(errno.EIO, "launch failed")):
            with self.assertRaises(KaraokeError) as raised:
                self.render()
        self.assertEqual(raised.exception.code, "render_failed")
        self.assertEqual({sig: signal.getsignal(sig) for sig in previous}, previous)
        self.assertEqual(self.output.read_bytes(), b"previous complete video")
        self.assertFalse(list(self.root.glob(".multi-asr-karaoke-*")))


class KaraokeExclusivePublicationTests(unittest.TestCase):
    def test_text_export_keeps_a_target_created_after_the_initial_check(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source, output = root / "input.json", root / "new.json"
            source.write_text(json.dumps({"lines": []}), encoding="utf-8")
            def race(staged, target, *, overwrite=False):
                Path(target).write_bytes(b"concurrent file")
                publish_file(staged, target, overwrite=overwrite)
            with patch("multi_asr_backend.karaoke.publish_file", side_effect=race):
                with self.assertRaises(KaraokeError) as raised:
                    write_karaoke_export(source, output=output, export_format="json")
            self.assertEqual(raised.exception.code, "output_exists")
            self.assertEqual(output.read_bytes(), b"concurrent file")
            self.assertFalse(list(root.glob(".multi-asr-lyrics-*")))

    def test_render_keeps_a_target_created_during_encoding(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source, media, output = root / "input.json", root / "input.mp4", root / "new.mp4"
            source.write_text(json.dumps({"lines": []}), encoding="utf-8")
            media.write_bytes(b"not decoded")
            def encode(command, **_kwargs):
                Path(command[-1]).write_bytes(b"new render")
                output.write_bytes(b"concurrent file")
                return SimpleNamespace(returncode=0, communicate=lambda: ("", ""), poll=lambda: 0)
            with patch("multi_asr_backend.karaoke.shutil.which", return_value="/fake/ffmpeg"), patch("multi_asr_backend.karaoke._ffmpeg_filter_names", return_value={"ass"}), patch("multi_asr_backend.karaoke.subprocess.Popen", side_effect=encode):
                with self.assertRaises(KaraokeError) as raised:
                    render_karaoke_video(source, media=media, output=output)
            self.assertEqual(raised.exception.code, "output_exists")
            self.assertEqual(output.read_bytes(), b"concurrent file")
            self.assertFalse(list(root.glob(".multi-asr-karaoke-*")))
