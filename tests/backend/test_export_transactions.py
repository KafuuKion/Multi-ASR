"""Handled export failures using tiny files and injected filesystem errors."""

from __future__ import annotations

import contextlib
import errno
import io
import json
import os
from pathlib import Path
import tempfile
import signal
import unittest
from unittest.mock import patch

from multi_asr_backend import __main__ as backend
from multi_asr_backend.exporters import ExportCancelled, ExportError, write_exports
from multi_asr_backend.output_transactions import publish_file


class ExportTransactionTests(unittest.TestCase):
    def prepare(self, directory: str) -> tuple[Path, Path, dict[Path, bytes]]:
        root = Path(directory).resolve()
        source = root / "input.json"
        source.write_text(json.dumps({"text": "Hello", "segments": [{"text": "Hello", "startSeconds": 1, "endSeconds": 2}]}), encoding="utf-8")
        output = root / "exports"
        output.mkdir()
        original = {output / f"input.{suffix}": f"old {suffix}".encode() for suffix in ("txt", "timestamps.txt", "json", "srt", "vtt")}
        for target, content in original.items():
            target.write_bytes(content)
        (output / "keep.me").write_bytes(b"unrelated")
        return source, output, original

    def assert_originals(self, output: Path, original: dict[Path, bytes]) -> None:
        for target, content in original.items():
            self.assertEqual(target.read_bytes(), content)
        self.assertEqual((output / "keep.me").read_bytes(), b"unrelated")
        self.assertFalse(list(output.glob(".multi-asr-export-*")))

    def test_single_file_staging_failure_keeps_old_complete_file(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source, output, original = self.prepare(directory)
            target = output / "input.srt"
            with patch("multi_asr_backend.exporters.os.fsync", side_effect=OSError(errno.ENOSPC, "disk full")):
                with self.assertRaises(ExportError) as raised:
                    write_exports(source, output=target, export_format="srt", overwrite=True)
            self.assertEqual(raised.exception.code, "output_failed")
            self.assert_originals(output, original)

    def test_single_file_publication_failure_keeps_old_complete_file(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source, output, original = self.prepare(directory)
            with patch("multi_asr_backend.exporters.publish_file", side_effect=OSError(errno.EIO, "publication failed")):
                with self.assertRaises(ExportError) as raised:
                    write_exports(source, output=output / "input.srt", export_format="srt", overwrite=True)
            self.assertEqual(raised.exception.code, "output_failed")
            self.assert_originals(output, original)

    def test_single_file_real_term_and_int_cancel_before_publication(self) -> None:
        for signum in (signal.SIGTERM, signal.SIGINT):
            with self.subTest(signal=signum), tempfile.TemporaryDirectory() as directory:
                source, output, original = self.prepare(directory)
                previous = {sig: signal.getsignal(sig) for sig in (signal.SIGTERM, signal.SIGINT)}
                fsync = os.fsync
                returned_after_signal = []
                def cancel_after_staging(descriptor):
                    fsync(descriptor)
                    os.kill(os.getpid(), signum)
                    returned_after_signal.append(True)
                with patch("multi_asr_backend.exporters.os.fsync", side_effect=cancel_after_staging):
                    with self.assertRaises(ExportCancelled):
                        write_exports(source, output=output / "input.srt", export_format="srt", overwrite=True)
                self.assertEqual(returned_after_signal, [True])
                self.assertEqual({sig: signal.getsignal(sig) for sig in previous}, previous)
                self.assert_originals(output, original)

    def test_single_file_signal_after_atomic_publication_keeps_committed_result(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source, output, _original = self.prepare(directory)
            previous = {sig: signal.getsignal(sig) for sig in (signal.SIGTERM, signal.SIGINT)}
            def signal_after_commit(staged, target, *, overwrite=False):
                publish_file(staged, target, overwrite=overwrite)
                os.kill(os.getpid(), signal.SIGTERM)
            with patch("multi_asr_backend.exporters.publish_file", side_effect=signal_after_commit):
                event = write_exports(source, output=output / "input.srt", export_format="srt", overwrite=True)
            self.assertEqual(event["event"], "export.result")
            self.assertIn("00:00:01,000 --> 00:00:02,000", (output / "input.srt").read_text())
            self.assertEqual({sig: signal.getsignal(sig) for sig in previous}, previous)
            self.assertFalse(list(output.glob(".multi-asr-export-*")))

    def test_all_format_staging_failure_does_not_move_old_files(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source, output, original = self.prepare(directory)
            with patch("multi_asr_backend.exporters.os.fsync", side_effect=OSError(errno.ENOSPC, "disk full")):
                with self.assertRaises(ExportError):
                    write_exports(source, output=output, export_format="all", overwrite=True)
            self.assert_originals(output, original)

    def test_all_format_partial_publication_restores_every_old_file(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source, output, original = self.prepare(directory)
            calls = 0
            def fail_second(staged, target, *, overwrite=False):
                nonlocal calls
                calls += 1
                if calls == 2:
                    raise OSError(errno.EIO, "publication failed")
                publish_file(staged, target, overwrite=overwrite)
            with patch("multi_asr_backend.exporters.publish_file", side_effect=fail_second):
                with self.assertRaises(ExportError) as raised:
                    write_exports(source, output=output, export_format="all", overwrite=True)
            self.assertEqual(calls, 2)
            self.assertEqual(raised.exception.code, "output_failed")
            self.assert_originals(output, original)

    def test_all_format_backup_failure_restores_files_already_moved(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source, output, original = self.prepare(directory)
            replace = os.replace
            def fail_second_backup(source_path, target_path):
                if Path(target_path).name == "old-1":
                    raise OSError(errno.EIO, "backup failed")
                replace(source_path, target_path)
            with patch("multi_asr_backend.exporters.os.replace", side_effect=fail_second_backup):
                with self.assertRaises(ExportError) as raised:
                    write_exports(source, output=output, export_format="all", overwrite=True)
            self.assertEqual(raised.exception.code, "output_failed")
            self.assert_originals(output, original)

    def test_all_format_interruption_rolls_back_before_propagating(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source, output, original = self.prepare(directory)
            calls = 0
            def interrupt_second(staged, target, *, overwrite=False):
                nonlocal calls
                calls += 1
                if calls == 2:
                    raise KeyboardInterrupt()
                publish_file(staged, target, overwrite=overwrite)
            with patch("multi_asr_backend.exporters.publish_file", side_effect=interrupt_second):
                with self.assertRaises(KeyboardInterrupt):
                    write_exports(source, output=output, export_format="all", overwrite=True)
            self.assert_originals(output, original)

    def test_real_sigterm_after_backup_restores_files_and_previous_handlers(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source, output, original = self.prepare(directory)
            previous = {signum: signal.getsignal(signum) for signum in (signal.SIGTERM, signal.SIGINT)}
            replace = os.replace
            returned_after_signal = []
            def cancel_after_backup(source_path, target_path):
                replace(source_path, target_path)
                if Path(target_path).name == "old-0":
                    os.kill(os.getpid(), signal.SIGTERM)
                    returned_after_signal.append(True)
            with patch("multi_asr_backend.exporters.os.replace", side_effect=cancel_after_backup):
                with self.assertRaises(ExportCancelled):
                    write_exports(source, output=output, export_format="all", overwrite=True)
            self.assertEqual(returned_after_signal, [True])
            self.assertEqual({signum: signal.getsignal(signum) for signum in previous}, previous)
            self.assert_originals(output, original)

    def test_real_term_and_int_after_publication_roll_back_before_canceling(self) -> None:
        for signum in (signal.SIGTERM, signal.SIGINT):
            with self.subTest(signal=signum), tempfile.TemporaryDirectory() as directory:
                source, output, original = self.prepare(directory)
                previous = {sig: signal.getsignal(sig) for sig in (signal.SIGTERM, signal.SIGINT)}
                returned_after_signal = []
                def cancel_after_publish(staged, target, *, overwrite=False):
                    publish_file(staged, target, overwrite=overwrite)
                    os.kill(os.getpid(), signum)
                    returned_after_signal.append(True)
                with patch("multi_asr_backend.exporters.publish_file", side_effect=cancel_after_publish):
                    with self.assertRaises(ExportCancelled):
                        write_exports(source, output=output, export_format="all", overwrite=True)
                self.assertEqual(returned_after_signal, [True])
                self.assertEqual({sig: signal.getsignal(sig) for sig in previous}, previous)
                self.assert_originals(output, original)

    def test_backend_real_term_cancellation_emits_event_and_returns_130(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source, output, original = self.prepare(directory)
            events = io.StringIO()
            previous = signal.getsignal(signal.SIGTERM)
            def cancel_after_publish(staged, target, *, overwrite=False):
                publish_file(staged, target, overwrite=overwrite)
                os.kill(os.getpid(), signal.SIGTERM)
            with contextlib.redirect_stdout(events), patch("multi_asr_backend.exporters.publish_file", side_effect=cancel_after_publish):
                status = backend.main(["export.write", str(source), "--output", str(output), "--format", "all", "--overwrite"])
            self.assertEqual(status, 130)
            self.assertEqual(json.loads(events.getvalue())["event"], "export.canceled")
            self.assertEqual(signal.getsignal(signal.SIGTERM), previous)
            self.assert_originals(output, original)

    def test_real_term_rollback_failure_retains_backups_and_restores_handler(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source, output, original = self.prepare(directory)
            replace = os.replace
            previous = signal.getsignal(signal.SIGTERM)
            def cancel_after_publish(staged, target, *, overwrite=False):
                publish_file(staged, target, overwrite=overwrite)
                os.kill(os.getpid(), signal.SIGTERM)
            def fail_first_restore(source_path, target_path):
                if Path(source_path).name == "old-0":
                    raise OSError(errno.EACCES, "restore denied")
                replace(source_path, target_path)
            with (
                patch("multi_asr_backend.exporters.publish_file", side_effect=cancel_after_publish),
                patch("multi_asr_backend.exporters.os.replace", side_effect=fail_first_restore),
            ):
                with self.assertRaises(ExportError) as raised:
                    write_exports(source, output=output, export_format="all", overwrite=True)
            self.assertEqual(raised.exception.code, "output_rollback_failed")
            recovery = raised.exception.recovery_path
            self.assertTrue((recovery / "recovery.json").is_file())
            self.assertEqual((recovery / "old-0").read_bytes(), original[output / "input.txt"])
            self.assertEqual(signal.getsignal(signal.SIGTERM), previous)
            self.assertEqual((output / "keep.me").read_bytes(), b"unrelated")

    def test_rollback_failure_keeps_only_old_backup_and_recovery_manifest(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source, output, original = self.prepare(directory)
            replace = os.replace
            calls = 0
            def fail_second(staged, target, *, overwrite=False):
                nonlocal calls
                calls += 1
                if calls == 2:
                    raise OSError(errno.EIO, "publication failed")
                publish_file(staged, target, overwrite=overwrite)
            def fail_first_restore(source_path, target_path):
                if Path(source_path).name == "old-0":
                    raise OSError(errno.EACCES, "restore denied")
                replace(source_path, target_path)
            with (
                patch("multi_asr_backend.exporters.publish_file", side_effect=fail_second),
                patch("multi_asr_backend.exporters.os.replace", side_effect=fail_first_restore),
            ):
                with self.assertRaises(ExportError) as raised:
                    write_exports(source, output=output, export_format="all", overwrite=True)
            error = raised.exception
            self.assertEqual(error.code, "output_rollback_failed")
            recovery = error.recovery_path
            self.assertIsNotNone(recovery)
            self.assertTrue(recovery.is_dir())
            self.assertEqual(error.as_event()["error"]["recoveryPath"], str(recovery))
            manifest = json.loads((recovery / "recovery.json").read_text())
            first = manifest["files"][0]
            self.assertEqual(Path(first["backup"]).read_bytes(), original[Path(first["target"])])
            self.assertIn(str(recovery), str(error))
            for target, content in original.items():
                if target != Path(first["target"]):
                    self.assertEqual(target.read_bytes(), content)
            self.assertEqual((output / "keep.me").read_bytes(), b"unrelated")

    def test_rollback_preserves_concurrent_replacement_and_the_old_backup(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source, output, original = self.prepare(directory)
            calls = 0
            first_target = None
            def replace_before_failure(staged, target, *, overwrite=False):
                nonlocal calls, first_target
                calls += 1
                if calls == 2:
                    incoming = Path(directory) / "concurrent"
                    incoming.write_bytes(b"concurrent replacement")
                    os.replace(incoming, first_target)
                    raise OSError(errno.EIO, "publication failed")
                first_target = Path(target)
                publish_file(staged, target, overwrite=overwrite)
            with patch("multi_asr_backend.exporters.publish_file", side_effect=replace_before_failure):
                with self.assertRaises(ExportError) as raised:
                    write_exports(source, output=output, export_format="all", overwrite=True)
            self.assertEqual(raised.exception.code, "output_rollback_failed")
            self.assertEqual(first_target.read_bytes(), b"concurrent replacement")
            self.assertEqual((raised.exception.recovery_path / "old-0").read_bytes(), original[first_target])
            self.assertEqual((output / "keep.me").read_bytes(), b"unrelated")

    def test_no_overwrite_collision_rolls_back_new_files_and_keeps_competitor(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source, _existing, _original = self.prepare(directory)
            output = Path(directory).resolve() / "new-exports"
            calls = 0
            competitor = None
            def race_second(staged, target, *, overwrite=False):
                nonlocal calls, competitor
                calls += 1
                if calls == 2:
                    competitor = Path(target)
                    competitor.write_bytes(b"concurrent file")
                publish_file(staged, target, overwrite=overwrite)
            with patch("multi_asr_backend.exporters.publish_file", side_effect=race_second):
                with self.assertRaises(ExportError) as raised:
                    write_exports(source, output=output, export_format="all")
            self.assertEqual(raised.exception.code, "output_exists")
            self.assertEqual(competitor.read_bytes(), b"concurrent file")
            self.assertEqual(list(output.iterdir()), [competitor])

    def test_unsupported_atomic_publication_has_a_structured_error(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source, output, original = self.prepare(directory)
            target = output / "new.srt"
            with patch("multi_asr_backend.exporters.publish_file", side_effect=OSError(errno.ENOTSUP, "exclusive publication unsupported")):
                with self.assertRaises(ExportError) as raised:
                    write_exports(source, output=target, export_format="srt")
            self.assertEqual(raised.exception.code, "atomic_publication_unsupported")
            self.assertFalse(target.exists())
            self.assert_originals(output, original)

    def test_successful_all_export_publishes_complete_set_and_cleans_staging(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            source, output, original = self.prepare(directory)
            result = write_exports(source, output=output, export_format="all", overwrite=True)
            self.assertEqual(len(result["files"]), len(original))
            for target, content in original.items():
                self.assertNotEqual(target.read_bytes(), content)
            self.assertIn("00:00:01,000 --> 00:00:02,000", (output / "input.srt").read_text())
            self.assertEqual((output / "keep.me").read_bytes(), b"unrelated")
            self.assertFalse(list(output.glob(".multi-asr-export-*")))
