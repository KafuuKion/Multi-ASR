"""Batch CLI acceptance with tiny inputs and real, model-free subprocesses."""

from __future__ import annotations

from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import signal
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

from multi_asr_backend import batch, cli


WORKER = r"""
import json
from pathlib import Path
import sys

source, task = Path(sys.argv[1]), sys.argv[2]
def send(event, **fields):
    print(json.dumps(dict(protocolVersion=1, taskId=task, event=event, **fields)), flush=True)
mode = source.read_text(encoding="utf-8")
if mode == "fail":
    send("transcription.error", error={"code": "invalid_media", "message": "damaged input"})
    raise SystemExit(2)
send("transcription.started", startSeconds=0, endSeconds=1.9)
send("transcription.segment", segmentIndex=0, startSeconds=0.25, endSeconds=2.0, text="batch transcript")
if mode == "partial":
    raise SystemExit(0)
send(
    "transcription.complete",
    text="batch transcript", language="English", audioStreamIndex=0, modelId="fixture",
    decodedAudioSeconds=2.0, segmentCount=(2 if mode == "wrong count" else 1),
    truncated=(mode == "truncated"),
)
"""


class BatchCLITests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.inputs = self.root / "source"
        self.inputs.mkdir()
        self.outputs = self.root / "transcripts"

    def source(self, name: str, mode: str = "ok") -> Path:
        path = self.inputs / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(mode, encoding="utf-8")
        return path

    @staticmethod
    def fixture_worker(job, options, directory, task):
        return [sys.executable, "-c", WORKER, str(job.source), task]

    def call(self, *args: str, worker=None) -> tuple[int, list[dict]]:
        output = io.StringIO()
        arguments = [
            "batch", "--input-dir", str(self.inputs), "--output-dir", str(self.outputs), *args,
        ]
        with redirect_stdout(output), mock.patch.object(batch, "_worker_command", side_effect=worker or self.fixture_worker):
            status = cli.main(arguments)
        return status, [json.loads(line) for line in output.getvalue().splitlines()]

    def test_dry_run_lists_nested_and_root_paths_without_creating_output(self):
        self.source("根 录音.MP3")
        self.source("嵌套/根 录音.mp3")
        self.source("notes.txt")
        self.source("录音.mp3.bak")
        (self.inputs / "file-link.mp3").symlink_to(self.inputs / "根 录音.MP3")
        (self.inputs / "dir-link").symlink_to(self.inputs / "嵌套", target_is_directory=True)
        status, events = self.call("--dry-run", worker=mock.Mock(side_effect=AssertionError("model started")))
        self.assertEqual(status, 0)
        self.assertEqual(events[0]["event"], "batch.plan")
        self.assertEqual(events[0]["total"], 2)
        self.assertEqual([line["relativeOutputPath"] for line in events[1:]], ["根 录音.txt", "嵌套/根 录音.txt"])
        self.assertFalse(self.outputs.exists())

    def test_plan_rejects_aliases_escape_inputs_and_symlink_target(self):
        self.source("Example.mp3")
        self.source("sub/example.MP3")
        for template in ("{stem}.{ext}", "../{stem}.{ext}", "{stem.__class__}", ".multi-asr-batch/{stem}"):
            with self.subTest(template=template):
                status, events = self.call("--dry-run", "--name-template", template)
                self.assertEqual(status, 2)
                self.assertEqual(events[-1]["event"], "cli.error")
                self.assertFalse(self.outputs.exists())
        self.outputs.mkdir()
        target = self.outputs / "Example.txt"
        target.symlink_to(self.inputs / "Example.mp3")
        status, events = self.call("--dry-run")
        self.assertEqual(status, 2)
        self.assertEqual(events[-1]["error"]["code"], "invalid_output_path")
        self.outputs = self.inputs
        status, events = self.call("--dry-run", "--name-template", "{parent}/{stem}.mp3")
        self.assertEqual(status, 2)
        self.assertEqual(events[-1]["error"]["code"], "output_overlaps_input")

    def test_nested_output_directory_excluded_even_with_mp3_suffix_output(self):
        self.source("input.mp3")
        self.outputs = self.inputs / "output"
        self.outputs.mkdir()
        (self.outputs / "previous.mp3").write_text("not an input", encoding="utf-8")
        status, events = self.call("--dry-run", "--name-template", "{stem}.mp3")
        self.assertEqual(status, 0)
        self.assertEqual(events[0]["total"], 1)
        self.assertEqual(events[-1]["relativeInputPath"], "input.mp3")

    def test_file_failure_does_not_stop_other_files_and_manifest_matches_stdout(self):
        self.source("a_bad.mp3", "fail")
        self.source("b_good.mp3")
        self.source("c_partial.mp3", "partial")
        self.source("d_truncated.mp3", "truncated")
        self.source("e_count.mp3", "wrong count")
        status, events = self.call("--jobs", "2", "--format", "json")
        self.assertEqual(status, 1)
        self.assertEqual(events[0]["event"], "batch.started")
        manifest = Path(events[0]["manifestPath"])
        self.assertEqual([json.loads(line) for line in manifest.read_text().splitlines()], events)
        self.assertEqual(events[-1]["failed"], 4)
        self.assertEqual(events[-1]["completed"], 1)
        errors = {item["relativeInputPath"]: item["error"]["code"] for item in events if item["event"] == "batch.file.failed"}
        self.assertEqual(errors, {
            "a_bad.mp3": "invalid_media", "c_partial.mp3": "transcription_failed",
            "d_truncated.mp3": "truncated_transcription", "e_count.mp3": "invalid_worker_output",
        })
        result = json.loads((self.outputs / "b_good.json").read_text())
        self.assertEqual(result["selectionEndSeconds"], 2.0)
        self.assertEqual(result["segments"][0]["endSeconds"], 2.0)
        self.assertEqual(list(self.outputs.glob("*.json")), [self.outputs / "b_good.json"])

    def test_retry_verifies_input_options_and_output_hash(self):
        source = self.source("input.mp3")
        status, events = self.call("--format", "srt")
        self.assertEqual(status, 0)
        self.assertIn("00:00:00,250 --> 00:00:02,000", (self.outputs / "input.srt").read_text())
        blocked = mock.Mock(side_effect=AssertionError("verified outputs must skip"))
        status, skipped = self.call("--format", "srt", worker=blocked)
        self.assertEqual(status, 0)
        self.assertEqual(skipped[-2]["reason"], "verified_receipt")
        blocked.assert_not_called()
        status, changed = self.call("--format", "srt", "--language", "Chinese", worker=blocked)
        self.assertEqual(status, 1)
        self.assertEqual(changed[-2]["error"]["code"], "unverified_output")
        source.write_text("changed", encoding="utf-8")
        status, changed = self.call("--format", "srt", worker=blocked)
        self.assertEqual(status, 1)
        self.assertEqual(changed[-2]["error"]["code"], "unverified_output")
        status, replaced = self.call("--format", "srt", "--overwrite")
        self.assertEqual(status, 0)
        self.assertEqual(replaced[-1]["completed"], 1)
        (self.outputs / "input.srt").write_text("manually edited", encoding="utf-8")
        status, bad = self.call("--format", "srt", worker=blocked)
        self.assertEqual(status, 1)
        self.assertEqual(bad[-2]["error"]["code"], "unverified_output")
        status, skipped = self.call("--format", "srt", "--skip-existing", worker=blocked)
        self.assertEqual(status, 0)
        self.assertEqual(skipped[-2]["reason"], "explicit_skip_existing")
        self.assertEqual((self.outputs / "input.srt").read_text(), "manually edited")
        blocked.assert_not_called()

    def test_cancel_during_spawn_owns_grandchild_and_leaves_no_output(self):
        self.source("a_active.mp3")
        self.source("b_queued.mp3")
        heartbeat = self.root / "heartbeat"
        grandchild = (
            "import sys,time; f=open(sys.argv[1],'ab',buffering=0); "
            "exec(\"while True:\\n f.write(b'x')\\n time.sleep(0.02)\")"
        )
        worker = f"import subprocess,sys,time; subprocess.Popen([sys.executable, '-c', {grandchild!r}, sys.argv[1]]); time.sleep(10)"
        original_popen = batch.subprocess.Popen
        previous_handler = signal.getsignal(signal.SIGTERM)
        ready = threading.Event()

        def start_then_signal(*args, **kwargs):
            process = original_popen(*args, **kwargs)
            try:
                deadline = time.monotonic() + 2
                while not heartbeat.exists() and time.monotonic() < deadline:
                    time.sleep(0.01)
                ready.set()
                os.kill(os.getpid(), signal.SIGTERM)
                return process
            except BaseException:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
                raise

        with mock.patch.object(batch.subprocess, "Popen", side_effect=start_then_signal):
            status, events = self.call(worker=lambda *args: [sys.executable, "-c", worker, str(heartbeat)])
        self.assertTrue(ready.is_set())
        self.assertTrue(heartbeat.exists())
        size = heartbeat.stat().st_size
        time.sleep(0.1)
        self.assertEqual(heartbeat.stat().st_size, size)
        self.assertEqual(signal.getsignal(signal.SIGTERM), previous_handler)
        self.assertEqual(status, 130)
        self.assertEqual(events[-1]["canceled"], 2)
        self.assertEqual(len([item for item in events if item["event"] == "batch.file.started"]), 1)
        self.assertFalse(list(self.outputs.glob("*.txt")))


if __name__ == "__main__":
    unittest.main()
