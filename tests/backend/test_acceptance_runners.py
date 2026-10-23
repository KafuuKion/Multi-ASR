"""Acceptance harness regressions using disposable metadata and short process trees."""

from __future__ import annotations

import json
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))

from acceptance_runner import CommandProcessTree, ProcessIdentity, process_snapshot, run_command, source_snapshot, validate_bundle_source
import run_mvp_checks
import run_model_acceptance
from smoke_packaged_app import resolve_bundle_binary


class AcceptanceMetadataTests(unittest.TestCase):
    def test_saving_evidence_does_not_make_unchanged_packaged_source_stale(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "app/Sources/Main.swift"
            source.parent.mkdir(parents=True)
            source.write_text("original")
            subprocess.run(["git", "init", "-q", str(root)], check=True)
            subprocess.run(["git", "-C", str(root), "add", "app"], check=True)
            subprocess.run(["git", "-C", str(root), "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "fixture"], check=True)
            before = source_snapshot(root)
            evidence = root / "data/results/acceptance.json"
            evidence.parent.mkdir(parents=True)
            evidence.write_text('{"status":"passed"}')
            self.assertEqual(before, source_snapshot(root))
            source.write_text("changed")
            after = source_snapshot(root)
            self.assertTrue(after["dirty"])
            self.assertNotEqual(before["fingerprint"], after["fingerprint"])

    def test_committed_evidence_keeps_bundle_valid_but_committed_source_change_does_not(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "app/Sources/Main.swift"
            source.parent.mkdir(parents=True)
            source.write_text("original")

            def git(*arguments: str) -> None:
                subprocess.run(["git", "-C", str(root), *arguments], check=True)

            def commit(message: str) -> None:
                git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", message)

            git("init", "-q")
            git("add", "app")
            commit("source")
            before = source_snapshot(root)
            metadata = {"MultiASRSourceRevision": before["shortRevision"], "MultiASRSourceDirty": before["dirty"],
                        "MultiASRSourceFingerprint": before["fingerprint"], "MultiASRRepositoryHead": before["headRevision"]}
            evidence = root / "data/results/acceptance.json"
            evidence.parent.mkdir(parents=True)
            evidence.write_text('{"status":"passed"}')
            git("add", "data")
            commit("evidence only")
            after_evidence = source_snapshot(root)
            self.assertNotEqual(before["headRevision"], after_evidence["headRevision"])
            for key in ("revision", "shortRevision", "dirty", "fingerprint"):
                self.assertEqual(before[key], after_evidence[key], key)
            validate_bundle_source(metadata, after_evidence)

            source.write_text("changed")
            with self.assertRaises(ValueError):
                validate_bundle_source(metadata, source_snapshot(root))
            git("add", "app")
            commit("source changed")
            after_source = source_snapshot(root)
            self.assertFalse(after_source["dirty"])
            self.assertEqual(after_source["headRevision"], after_source["revision"])
            self.assertNotEqual(before["revision"], after_source["revision"])
            self.assertNotEqual(before["fingerprint"], after_source["fingerprint"])
            with self.assertRaisesRegex(ValueError, "source revision"):
                validate_bundle_source(metadata, after_source)

    def test_bundle_uses_plist_executable_even_when_stale_binary_exists(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / "Multi-ASR.app"
            binaries = app / "Contents/MacOS"
            binaries.mkdir(parents=True)
            for name in ("Multi-ASR", "MultiASRApp"):
                binary = binaries / name
                binary.write_text("#!/bin/sh\nexit 0\n")
                binary.chmod(0o755)
            with (app / "Contents/Info.plist").open("wb") as stream:
                plistlib.dump({"CFBundleExecutable": "Multi-ASR"}, stream)
            binary, _ = resolve_bundle_binary(app)
            self.assertEqual(binary.name, "Multi-ASR")

    def test_stale_revision_or_dirty_marker_cannot_claim_current_build(self) -> None:
        source = {"revision": "a" * 40, "shortRevision": "a" * 12, "dirty": True, "fingerprint": "content"}
        metadata = {"MultiASRSourceRevision": "a" * 12, "MultiASRSourceDirty": True, "MultiASRSourceFingerprint": "content"}
        validate_bundle_source(metadata, source)
        for change in ({"MultiASRSourceRevision": "b" * 12}, {"MultiASRSourceDirty": False}, {"MultiASRSourceFingerprint": "old"}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                validate_bundle_source({**metadata, **change}, source)
        with self.assertRaises(ValueError):
            validate_bundle_source({"MultiASRSourceRevision": "a" * 12}, source)

    def test_fingerprint_detects_new_uncommitted_source_content(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "app/Sources/Main.swift"
            source.parent.mkdir(parents=True)
            source.write_text("before")
            def git_output(command: list[str]) -> bytes:
                if "rev-parse" in command:
                    return b"b" * 40 + b"\n"
                if "rev-list" in command:
                    return b"a" * 40 + b"\n"
                if "status" in command:
                    return b" M app/Sources/Main.swift\n"
                return b"app/Sources/Main.swift\0"
            with patch("acceptance_runner.subprocess.check_output", side_effect=git_output):
                before = source_snapshot(root)
                source.write_text("after")
                after = source_snapshot(root)
            self.assertTrue(before["dirty"])
            self.assertEqual(before["headRevision"], "b" * 40)
            self.assertEqual(before["revision"], "a" * 40)
            self.assertEqual(before["revision"], after["revision"])
            self.assertNotEqual(before["fingerprint"], after["fingerprint"])

    def test_mvp_stops_at_first_failure_and_preserves_stage_report(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            result_path = Path(directory) / "result.json"
            def fail_first(*arguments: object) -> dict:
                pending = json.loads(result_path.read_text())
                self.assertEqual(pending["pendingCheck"], "backend-unit-tests")
                return {"name": "backend-unit-tests", "status": "failed", "output": "fixture"}
            with patch.object(run_mvp_checks, "RESULT_PATH", result_path), patch.object(run_mvp_checks, "source_snapshot", return_value={"revision": "fixture"}), patch.object(run_mvp_checks, "run", side_effect=fail_first) as runner, patch.object(run_mvp_checks.signal, "signal"):
                self.assertEqual(run_mvp_checks.main(), 1)
            self.assertEqual(runner.call_count, 1)
            result = json.loads(result_path.read_text())
            self.assertEqual(len(result["checks"]), 1)
            self.assertNotIn("pendingCheck", result)


class AcceptanceProcessCleanupTests(unittest.TestCase):
    def test_custom_snapshot_reader_preserves_identity_checks(self) -> None:
        class Process:
            pid = 12
            def poll(self):
                return None
        original = ProcessIdentity(12, 1, 12, "first-start")
        snapshots = iter(({12: original}, {12: ProcessIdentity(12, 1, 12, "reused-start")}))
        tree = CommandProcessTree(Process(), snapshot_reader=lambda: next(snapshots))
        tree.capture()
        with patch("acceptance_runner.os.kill") as kill:
            tree.signal_recorded([original], signal.SIGTERM)
        kill.assert_not_called()

    def test_pid_reuse_identity_is_not_a_match(self) -> None:
        recorded = ProcessIdentity(12, 1, 12, "first-start")
        self.assertFalse(recorded.matches(ProcessIdentity(12, 1, 12, "second-start")))
        self.assertFalse(recorded.matches(ProcessIdentity(12, 1, 99, "first-start")))

    def test_timeout_cleans_detached_descendant_and_leaves_other_work_running(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            child_pid = root / "child.pid"
            child_source = f"import os,signal,time; from pathlib import Path; signal.signal(signal.SIGTERM,signal.SIG_IGN); Path({str(child_pid)!r}).write_text(str(os.getpid())); time.sleep(30)"
            parent_source = f"import subprocess,sys,time; from pathlib import Path; child=subprocess.Popen([sys.executable,'-c',{child_source!r}],start_new_session=True,stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL);\nwhile not Path({str(child_pid)!r}).exists(): time.sleep(.01)\ntime.sleep(30)"
            unrelated = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                result = run_command([sys.executable, "-c", parent_source], cwd=root, timeout=0.6, termination_grace=0.2, poll_interval=0.05)
                self.assertEqual(result["status"], "timeout", result)
                self.assertTrue(child_pid.is_file())
                pid = int(child_pid.read_text())
                self.assertIn(pid, result["cleanup"]["recordedPIDs"])
                self.assertIn(pid, result["cleanup"]["killedPIDs"])
                self.assertNotIn(pid, process_snapshot())
                self.assertIsNone(unrelated.poll())
                self.assertLess(result["elapsedSeconds"], 4)
            finally:
                unrelated.terminate()
                unrelated.wait(timeout=2)
                if child_pid.is_file():
                    pid = int(child_pid.read_text())
                    if pid in process_snapshot():
                        os.kill(pid, signal.SIGKILL)

    def test_supervisor_gets_time_to_clean_up_before_forced_signals(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            marker = root / "cleaned"
            parent_source = (
                "import signal,subprocess,sys,time\nfrom pathlib import Path\n"
                "child=subprocess.Popen([sys.executable,'-c','import time; time.sleep(30)'],start_new_session=True)\n"
                "def stop(signum,frame):\n child.terminate()\n child.wait(timeout=1)\n"
                f" Path({str(marker)!r}).write_text('cleaned')\n raise SystemExit(0)\n"
                "signal.signal(signal.SIGTERM,stop)\ntime.sleep(30)\n"
            )
            result = run_command([sys.executable, "-c", parent_source], cwd=root, timeout=0.5, termination_grace=0.5, poll_interval=0.05)
            self.assertEqual(result["status"], "timeout", result)
            self.assertEqual(marker.read_text(), "cleaned")
            self.assertEqual(result["cleanup"]["killedPIDs"], [])
            self.assertEqual(result["cleanup"]["terminatedPIDs"], [])


class ModelCancellationEvidenceTests(unittest.TestCase):
    """Protocol/ownership fixtures only; no backend command or model is run."""

    def cancellation(self, directory: Path, *, lingering_worker=False, finished_before_signal=False):
        acceptance = run_model_acceptance.Acceptance.__new__(run_model_acceptance.Acceptance)
        acceptance.stage_started = time.monotonic()
        acceptance.evidence, acceptance.env = directory, {}
        acceptance.model_id = "fixture-8bit"
        acceptance.report = {"commands": [], "checks": []}
        acceptance.save = lambda: None
        task = "fixture-task"

        class Process:
            pid = 130001
            def __init__(self, command, **kwargs):
                self.command, self.stdout = command, kwargs["stdout"]
                self.returncode = 0 if finished_before_signal else None
                self.worker_alive = not finished_before_signal
                self.emit({"event": "transcription.started", "modelId": acceptance.model_id, "taskId": task})
                self.emit({"event": "transcription.progress", "stage": "chunk_started", "taskId": task})
                if finished_before_signal:
                    self.emit({"event": "transcription.progress", "stage": "chunk_completed", "taskId": task})
            def emit(self, event):
                self.stdout.write((json.dumps(event) + "\n").encode())
                self.stdout.flush()
            def poll(self):
                return self.returncode
            def wait(self, timeout=None):
                if self.returncode is None:
                    raise subprocess.TimeoutExpired(self.command, timeout)
                return self.returncode

        class Tree:
            def __init__(self, process, **kwargs):
                self.process = process
                self.identities = {process.pid: ProcessIdentity(process.pid, 1, process.pid, "supervisor-start"),
                                   130002: ProcessIdentity(130002, process.pid, 130002, "worker-start")}
                self.tracking_errors, self.term_pids, self.kill_pids = [], [], []
            def capture(self):
                return {pid: identity for pid, identity in self.identities.items()
                        if (pid == self.process.pid and self.process.returncode is None) or (pid == 130002 and self.process.worker_alive)}
            def signal_recorded(self, identities, sig):
                snapshot = self.capture()
                for identity in identities:
                    if not identity.matches(snapshot.get(identity.pid)):
                        continue
                    (self.kill_pids if sig == signal.SIGKILL else self.term_pids).append(identity.pid)
                    if identity.pid == self.process.pid:
                        self.process.emit({"event": "transcription.canceled", "taskId": task})
                        self.process.returncode = 130
                        self.process.worker_alive = lingering_worker
                    else:
                        self.process.worker_alive = False

        return acceptance, Process, Tree

    def test_cancellation_targets_supervisor_after_chunk_started_and_keeps_raw_events(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            acceptance, process, tree = self.cancellation(Path(directory))
            with patch.object(run_model_acceptance.subprocess, "Popen", process), patch.object(run_model_acceptance, "CommandProcessTree", tree):
                acceptance.cancel_model()
            result = acceptance.report["cancellation"]
            self.assertEqual(result["status"], "passed")
            self.assertNotIn("/usr/bin/time", result["command"])
            self.assertEqual(result["cancelSignal"]["supervisor"]["pid"], 130001)
            self.assertEqual(result["cancelSignal"]["triggerEvent"]["stage"], "chunk_started")
            self.assertTrue(result["beforeHelperCleanup"]["allRecordedDescendantsStopped"])
            self.assertFalse(result["helperCleanup"]["attempted"])
            self.assertEqual(result["rawEvents"][-1]["event"], "transcription.canceled")
            self.assertEqual(len(result["eventObservations"]), len(result["rawEvents"]))

    def test_helper_cleanup_cannot_turn_a_live_worker_into_production_success(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            acceptance, process, tree = self.cancellation(Path(directory), lingering_worker=True)
            with patch.object(run_model_acceptance.subprocess, "Popen", process), patch.object(run_model_acceptance, "CommandProcessTree", tree):
                with self.assertRaisesRegex(run_model_acceptance.AcceptanceFailure, "workers stopped before helper"):
                    acceptance.cancel_model()
            result = acceptance.report["cancellation"]
            self.assertFalse(result["beforeHelperCleanup"]["allRecordedDescendantsStopped"])
            self.assertEqual(result["beforeHelperCleanup"]["liveDescendants"][0]["pid"], 130002)
            self.assertEqual(result["helperCleanup"]["terminatedPIDs"], [130002])
            self.assertNotEqual(result["status"], "passed")

    def test_a_completed_chunk_is_not_reported_as_an_actual_cancellation(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            acceptance, process, tree = self.cancellation(Path(directory), finished_before_signal=True)
            with patch.object(run_model_acceptance.subprocess, "Popen", process), patch.object(run_model_acceptance, "CommandProcessTree", tree):
                with self.assertRaisesRegex(run_model_acceptance.AcceptanceFailure, "supervisor received SIGTERM"):
                    acceptance.cancel_model()
            result = acceptance.report["cancellation"]
            self.assertFalse(result["signalSent"])
            self.assertNotIn("cancelSignal", result)


if __name__ == "__main__":
    unittest.main()
