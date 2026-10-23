#!/usr/bin/env python3
"""Explicit, serial model download or short English process-smoke acceptance.

Examples: --stage download-low-memory; --stage file-low-memory;
--stage stream-low-memory; --stage cancel-low-memory. No default stage, all-mode, microphone, model
activation, quantization, package installation, or implicit model download.
"""

from __future__ import annotations

import argparse
import base64
from dataclasses import asdict
import datetime
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import time
import unicodedata
import uuid

from acceptance_runner import CommandProcessTree, atomic_report, process_snapshot, run_command, source_snapshot

ROOT = Path(__file__).resolve().parent.parent
PYTHON = ROOT / "backend/.venv/bin/python"
SAMPLE = ROOT / ".tmp/smoke-english.aiff"
REFERENCE_SCRIPT = ROOT / "scripts/generate_smoke_audio.sh"
MODEL_IDS = {
    "base": "qwen3-asr-0.6b-fp16", "aligner": "qwen3-forced-aligner-0.6b-fp16",
    "low-memory": "qwen3-asr-0.6b-8bit", "high-accuracy": "qwen3-asr-1.7b-8bit",
}
STAGES = ("download-base", "download-aligner", "download-low-memory", "download-high-accuracy",
          "file-base", "file-low-memory", "file-high-accuracy", "align", "stream-low-memory", "stream-high-accuracy", "cancel-low-memory")
MAX_SMALL_FILE = 5_000_000
CANCEL_TIMEOUT = 30


class AcceptanceFailure(RuntimeError):
    pass


def now() -> str:
    return datetime.datetime.now(datetime.timezone(datetime.timedelta(hours=8))).isoformat()


def sha256(path: Path) -> str:
    if path.stat().st_size > MAX_SMALL_FILE:
        raise AcceptanceFailure(f"Unexpectedly large evidence/sample file: {path}")
    return hashlib.sha256(path.read_bytes()).hexdigest()


def normalized(text: str) -> str:
    return "".join(character.casefold() for character in unicodedata.normalize("NFKC", text) if character.isalnum())


def read_events(path: Path) -> list[dict]:
    events = []
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        try:
            item = json.loads(line)
        except ValueError:
            continue
        if isinstance(item, dict) and isinstance(item.get("event"), str):
            events.append(item)
    return events


class Acceptance:
    def __init__(self, args: argparse.Namespace) -> None:
        self.args = args
        self.stage_started = time.monotonic()
        self.download = args.stage.startswith("download-")
        role = "aligner" if args.stage == "align" else args.stage.split("-", 1)[1]
        self.model_id = MODEL_IDS[role]
        self.evidence = ROOT / "data/results" / f"model-acceptance-{args.run_id}"
        self.output = ROOT / "outputs/acceptance-20261023/models" / args.run_id
        self.evidence.mkdir(parents=True, exist_ok=False)
        self.output.mkdir(parents=True, exist_ok=False)
        self.env = dict(os.environ)
        self.env.update({
            "PYTHONPATH": str(ROOT / "backend/src"), "PYTHONDONTWRITEBYTECODE": "1",
            "HF_HUB_DISABLE_XET": "1", "HF_HUB_DISABLE_PROGRESS_BARS": "1", "HF_HUB_DISABLE_TELEMETRY": "1",
            "HF_HUB_OFFLINE": "0" if self.download else "1", "TRANSFORMERS_OFFLINE": "0" if self.download else "1",
            "HF_DATASETS_OFFLINE": "1", "HF_HUB_DOWNLOAD_TIMEOUT": "30", "HF_HUB_ETAG_TIMEOUT": "15",
            "OMP_NUM_THREADS": "1", "OPENBLAS_NUM_THREADS": "1", "MKL_NUM_THREADS": "1",
            "VECLIB_MAXIMUM_THREADS": "1", "NUMEXPR_NUM_THREADS": "1", "TOKENIZERS_PARALLELISM": "false",
        })
        catalog_path = ROOT / "backend/model_catalog.json"
        catalog = json.loads(catalog_path.read_text())
        self.model = next((item for item in catalog["models"] if item["id"] == self.model_id), None)
        if self.model is None:
            raise AcceptanceFailure(f"Selected model ID is absent from the current catalog: {self.model_id}")
        self.report = {
            "schemaVersion": 1, "kind": "model-process-smoke", "runID": args.run_id, "startedAt": now(),
            "status": "running", "stage": args.stage, "modelID": self.model_id,
            "source": source_snapshot(ROOT), "runtimeEntry": str(PYTHON), "catalogSHA256": sha256(catalog_path),
            "catalogModel": self.model, "reportPath": str(args.report), "rawEvidenceDirectory": str(self.evidence),
            "outputDirectory": str(self.output), "modelFilesBefore": self.model_files(),
            "scope": {"realModelExecutionRequested": not self.download, "downloadOnly": self.download,
                      "qualityClaim": "process smoke only; no real accuracy, language coverage, long-file, or microphone acceptance",
                      "singleModelCommandAtATime": True, "offlineInference": not self.download,
                      "implicitModelDownloads": False, "modelActivationOrCatalogEdits": False,
                      "downloadTimeoutSeconds": args.download_timeout, "inferenceTimeoutSeconds": 180,
                      "maxSampleSeconds": 20, "threadEnvironmentLimit": 1,
                      "RSSMeasurement": "macOS /usr/bin/time -l for the supervised command and waited children; not total machine memory or a dedicated GPU-memory measurement"},
            "commands": [], "checks": [],
        }
        if args.stage == "cancel-low-memory":
            self.report["scope"].update({"inferenceTimeoutSeconds": CANCEL_TIMEOUT,
                                         "cancellationStageTimeoutSeconds": CANCEL_TIMEOUT,
                                         "RSSMeasurement": "Not collected for cancellation: the command directly owns the backend supervisor, without a time wrapper."})
        self.save()

    def save(self) -> None:
        atomic_report(self.args.report, self.report)

    def check(self, name: str, condition: bool, **evidence: object) -> None:
        self.report["checks"].append({"name": name, "status": "passed" if condition else "failed", **evidence})
        self.save()
        if not condition:
            raise AcceptanceFailure(name)

    def model_files(self) -> dict:
        directory = ROOT / "models" / self.model["localDirectory"]
        files = [{"name": name, "present": (directory / name).is_file(),
                  "bytes": (directory / name).stat().st_size if (directory / name).is_file() else None}
                 for name in self.model["requiredFiles"]]
        result = {"directory": str(directory), "requiredFiles": files, "weightsContentReadByRunner": False}
        receipt = directory / ".multi-asr-integrity.json"
        if receipt.is_file() and receipt.stat().st_size <= 100_000:
            result["productionIntegrityRecordSHA256"] = sha256(receipt)
            try:
                result["productionIntegrityRecord"] = json.loads(receipt.read_text())
            except (OSError, ValueError) as exc:
                result["productionIntegrityRecordReadError"] = str(exc)
        return result

    def command(self, label: str, command: list[str], timeout: float = 10) -> dict:
        result = run_command(command, cwd=ROOT, timeout=timeout, env=self.env, termination_grace=2, poll_interval=0.5)
        result["name"] = label
        self.report["commands"].append(result)
        self.save()
        if result["status"] == "interrupted":
            raise KeyboardInterrupt
        self.check(label, result["status"] == "passed" and result["exitCode"] == 0, exitCode=result["exitCode"])
        return result

    def sample(self) -> float:
        self.check("existing scripted sample is small and present", SAMPLE.is_file() and SAMPLE.stat().st_size <= MAX_SMALL_FILE)
        match = re.search(r'^spoken_text="([^"\n]+)"$', REFERENCE_SCRIPT.read_text(), re.MULTILINE)
        self.check("reference text found in generation script", match is not None)
        self.reference = match.group(1)
        ffprobe = shutil.which("ffprobe")
        self.check("ffprobe is already installed", ffprobe is not None)
        result = self.command("probe short sample", [ffprobe, "-v", "error", "-show_entries", "format=duration:stream=index,codec_type,sample_rate,channels", "-of", "json", str(SAMPLE)])
        probe = json.loads(result["output"])
        duration = float(probe["format"]["duration"])
        self.check("sample is bounded to 20 seconds", math.isfinite(duration) and 0 < duration <= 20, durationSeconds=duration)
        self.report["sample"] = {"path": str(SAMPLE), "bytes": SAMPLE.stat().st_size, "sha256": sha256(SAMPLE),
                                 "durationSeconds": duration, "probe": probe, "referenceText": self.reference,
                                 "referenceSource": str(REFERENCE_SCRIPT), "referenceSourceSHA256": sha256(REFERENCE_SCRIPT),
                                 "referenceProvenance": "Expected text from generation script; not an independently transcribed accuracy corpus"}
        self.save()
        return duration

    def run_model(self, arguments: list[str], *, stdin_path: Path | None = None) -> list[dict]:
        stdout = self.evidence / "backend.stdout.jsonl"
        stderr = self.evidence / "backend.stderr.txt"
        timeout = self.args.download_timeout if self.download else 180
        command = ["/usr/bin/time", "-l", str(PYTHON), "-m", "multi_asr_backend", *arguments]
        result = {"name": "single model command", "command": command, "timeoutSeconds": timeout, "status": "running",
                  "stdoutPath": str(stdout), "stderrPath": str(stderr), "stdinPath": None if stdin_path is None else str(stdin_path)}
        self.report["commands"].append(result)
        self.save()
        started = time.monotonic()
        process = None
        tree = None
        status = "failed"
        with stdout.open("xb") as output_stream, stderr.open("xb") as error_stream:
            input_stream = None if stdin_path is None else stdin_path.open("rb")
            try:
                process = subprocess.Popen(command, cwd=ROOT, env=self.env, stdin=subprocess.DEVNULL if input_stream is None else input_stream,
                                           stdout=output_stream, stderr=error_stream, start_new_session=True)
                tree = CommandProcessTree(process)
                last_report = 0.0
                while True:
                    tree.capture()
                    elapsed = time.monotonic() - started
                    if max(stdout.stat().st_size, stderr.stat().st_size) > MAX_SMALL_FILE:
                        status = "output_limit"
                        break
                    if elapsed >= timeout:
                        status = "timeout"
                        break
                    if time.monotonic() - last_report >= 2:
                        result.update({"elapsedSeconds": round(elapsed, 3), "stdoutBytes": stdout.stat().st_size, "stderrBytes": stderr.stat().st_size})
                        self.save()
                        last_report = time.monotonic()
                    try:
                        process.wait(timeout=min(0.5, timeout - elapsed))
                        status = "passed" if process.returncode == 0 else "failed"
                        break
                    except subprocess.TimeoutExpired:
                        pass
            except KeyboardInterrupt:
                status = "interrupted"
            finally:
                if tree is not None:
                    tree.finish(2, terminate_root=status in {"timeout", "interrupted", "output_limit"})
                if input_stream is not None:
                    input_stream.close()
                result.update({"status": status, "exitCode": None if process is None else process.returncode,
                               "elapsedSeconds": round(time.monotonic() - started, 3),
                               "cleanup": None if tree is None else {"recordedPIDs": sorted(tree.identities), "terminatedPIDs": tree.term_pids,
                                                                      "killedPIDs": tree.kill_pids, "trackingErrors": tree.tracking_errors}})
                if tree is not None and tree.tracking_errors:
                    result["status"] = status = "failed"
                self.save()
        errors = stderr.read_text(encoding="utf-8", errors="replace")
        rss = re.search(r"^\s*(\d+)\s+maximum resident set size\s*$", errors, re.MULTILINE)
        result["maximumResidentSetSizeBytes"] = int(rss.group(1)) if rss else None
        result["stdoutSHA256"], result["stderrSHA256"] = sha256(stdout), sha256(stderr)
        self.report["modelCommandElapsedSeconds"] = result["elapsedSeconds"]
        self.report["maximumResidentSetSizeBytes"] = result["maximumResidentSetSizeBytes"]
        self.save()
        if status == "interrupted":
            raise KeyboardInterrupt
        self.check("model command exited successfully and was drained", status == "passed" and result["exitCode"] == 0, exitCode=result["exitCode"])
        self.check("macOS peak RSS available", rss is not None, maximumResidentSetSizeBytes=result["maximumResidentSetSizeBytes"])
        events = read_events(stdout)
        self.check("backend did not report an error or cancellation", not any(item["event"].endswith((".error", ".canceled")) for item in events), events=[item["event"] for item in events])
        self.report["eventNames"] = [item["event"] for item in events]
        self.save()
        return events

    def cancel_model(self) -> None:
        """Cancel the real supervisor after model loading, before helper cleanup."""
        deadline = self.stage_started + CANCEL_TIMEOUT
        stdout, stderr = self.evidence / "backend.stdout.jsonl", self.evidence / "backend.stderr.txt"
        command = [str(PYTHON), "-m", "multi_asr_backend", "transcription.start", str(SAMPLE),
                   "--model-id", self.model_id, "--language", "English", "--chunk-seconds", "20"]
        result = {"name": "cancel actual backend supervisor", "command": command, "timeoutSeconds": CANCEL_TIMEOUT,
                  "status": "running", "stdoutPath": str(stdout), "stderrPath": str(stderr), "rawEvents": [], "eventObservations": [],
                  "triggerCondition": "transcription.started for the selected model, followed by the same task's transcription.progress stage=chunk_started, with a live recorded worker",
                  "triggerMeaning": "Model loading and chunk preparation completed; chunk processing has started. This does not establish first-token generation.",
                  "startedAt": now(), "stageElapsedBeforeCommandSeconds": round(time.monotonic() - self.stage_started, 3)}
        self.report["commands"].append(result)
        self.save()
        process = tree = None
        signal_sent = False
        interrupted = False
        failure = None
        task_id = None
        trigger = None
        pre_cleanup = None

        def snapshot_reader():
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("Cancellation stage reached its 30-second deadline.")
            return process_snapshot(timeout=min(0.5, remaining))

        def elapsed() -> float:
            return round(time.monotonic() - self.stage_started, 3)

        def live(snapshot):
            return [identity for pid, identity in tree.identities.items() if identity.matches(snapshot.get(pid))]

        def record_exit_before_cleanup() -> None:
            nonlocal pre_cleanup
            snapshot = tree.capture()
            descendants = [identity for identity in tree.identities.values() if identity.pid != process.pid]
            remaining = [identity for identity in live(snapshot) if identity.pid != process.pid]
            pre_cleanup = {"checkedAt": now(), "elapsedSeconds": elapsed(), "supervisorExitCode": process.poll(),
                           "recordedDescendants": [asdict(identity) for identity in descendants],
                           "liveDescendants": [asdict(identity) for identity in remaining],
                           "trackingErrors": list(tree.tracking_errors),
                           "allRecordedDescendantsStopped": bool(descendants) and not remaining and not tree.tracking_errors}
            result["beforeHelperCleanup"] = pre_cleanup
            # Persist the production outcome before any fallback signal is sent.
            self.save()

        with stdout.open("xb") as output_stream, stderr.open("xb") as error_stream:
            try:
                if deadline - time.monotonic() <= 3:
                    raise AcceptanceFailure("Insufficient cancellation-stage budget after preflight")
                process = subprocess.Popen(command, cwd=ROOT, env=self.env, stdin=subprocess.DEVNULL,
                                           stdout=output_stream, stderr=error_stream, start_new_session=True)
                tree = CommandProcessTree(process, snapshot_reader=snapshot_reader)
                result["supervisorPID"] = process.pid
                offset, pending = 0, b""
                # Reserve three seconds for identity-checked cleanup within the same deadline.
                while time.monotonic() < deadline - 3:
                    snapshot = tree.capture()
                    with stdout.open("rb") as reader:
                        reader.seek(offset)
                        chunk = reader.read(MAX_SMALL_FILE + 1)
                    offset += len(chunk)
                    pending += chunk
                    lines = pending.split(b"\n")
                    pending = lines.pop()
                    for line in lines:
                        try:
                            item = json.loads(line)
                        except ValueError:
                            continue
                        if not isinstance(item, dict) or not isinstance(item.get("event"), str):
                            continue
                        result["rawEvents"].append(item)
                        result["eventObservations"].append({"index": len(result["rawEvents"]) - 1, "observedAt": now(), "elapsedSeconds": elapsed()})
                        if item["event"] == "transcription.started" and item.get("modelId") == self.model_id:
                            task_id = item.get("taskId")
                        if task_id and item.get("taskId") == task_id and item["event"] == "transcription.progress" and item.get("stage") == "chunk_started":
                            trigger = item
                    terminal_seen = any(item["event"] in {"transcription.complete", "transcription.error", "transcription.canceled"}
                                        or (item["event"] == "transcription.progress" and item.get("stage") in {"chunk_completed", "completed"})
                                        for item in result["rawEvents"])
                    if trigger is not None and not signal_sent and not terminal_seen:
                        supervisor = tree.identities.get(process.pid)
                        workers = [identity for identity in live(snapshot) if identity.ppid == process.pid]
                        if supervisor is not None and supervisor.matches(snapshot.get(process.pid)) and workers and not tree.tracking_errors and process.poll() is None:
                            result["cancelSignal"] = {"signal": "SIGTERM", "target": "actual backend supervisor", "supervisor": asdict(supervisor),
                                                      "recordedWorkers": [asdict(identity) for identity in workers], "triggerEvent": trigger,
                                                      "requestedAt": now(), "elapsedSeconds": elapsed()}
                            tree.signal_recorded([supervisor], signal.SIGTERM)
                            signal_sent = process.pid in tree.term_pids
                            result["cancelSignal"]["sent"] = signal_sent
                            self.save()
                    if process.poll() is not None:
                        record_exit_before_cleanup()
                        break
                    if max(stdout.stat().st_size, stderr.stat().st_size) > MAX_SMALL_FILE:
                        failure = "Output exceeded the bounded evidence limit"
                        break
                    if terminal_seen and not signal_sent:
                        failure = "The task finished before a safe cancellation trigger was observed"
                        break
                    try:
                        process.wait(timeout=min(0.025, max(0, deadline - 3 - time.monotonic())))
                    except subprocess.TimeoutExpired:
                        pass
                else:
                    failure = "Cancellation did not finish before the cleanup reserve of the 30-second stage deadline"
            except KeyboardInterrupt:
                interrupted = True
            except Exception as exc:
                failure = f"{type(exc).__name__}: {exc}"
            finally:
                if tree is not None:
                    if pre_cleanup is None and process.poll() is not None:
                        record_exit_before_cleanup()
                    snapshot = tree.capture()
                    survivors = live(snapshot)
                    fallback = {"attempted": bool(survivors), "startedAt": now(), "elapsedSeconds": elapsed(), "terminatedPIDs": [], "killedPIDs": []}
                    result["helperCleanup"] = fallback
                    if survivors:
                        term_count, kill_count = len(tree.term_pids), len(tree.kill_pids)
                        tree.signal_recorded(survivors, signal.SIGTERM)
                        until = min(deadline - 0.5, time.monotonic() + 0.3)
                        while time.monotonic() < until:
                            if not live(tree.capture()):
                                break
                            time.sleep(min(0.025, max(0, until - time.monotonic())))
                        survivors = live(tree.capture())
                        if survivors:
                            tree.signal_recorded(survivors, signal.SIGKILL)
                        fallback["terminatedPIDs"], fallback["killedPIDs"] = tree.term_pids[term_count:], tree.kill_pids[kill_count:]
                    try:
                        process.wait(timeout=max(0, deadline - time.monotonic()))
                    except subprocess.TimeoutExpired:
                        failure = failure or "Supervisor did not stop within the stage deadline"
                    final_snapshot = tree.capture()
                    fallback["livenessVerified"] = not tree.tracking_errors
                    fallback["remainingRecordedProcesses"] = None if tree.tracking_errors else [asdict(identity) for identity in live(final_snapshot)]
                    result["recordedProcesses"] = [asdict(identity) for identity in tree.identities.values()]
                    result["trackingErrors"] = list(tree.tracking_errors)
                result.update({"exitCode": None if process is None else process.returncode, "finishedAt": now(), "elapsedSeconds": elapsed(),
                               "signalSent": signal_sent, "failure": failure, "status": "interrupted" if interrupted else "finished"})
                self.save()
        result["rawEvents"] = read_events(stdout)
        for index in range(len(result["eventObservations"]), len(result["rawEvents"])):
            result["eventObservations"].append({"index": index, "observedAt": now(), "elapsedSeconds": elapsed(), "observation": "final output drain"})
        result["stdoutSHA256"], result["stderrSHA256"] = sha256(stdout), sha256(stderr)
        self.report["eventNames"] = [item["event"] for item in result["rawEvents"]]
        self.report["cancellation"] = result
        self.save()
        if interrupted:
            raise KeyboardInterrupt
        self.check("loaded model chunk processing was observed and supervisor received SIGTERM", signal_sent, trigger=trigger)
        self.check("supervisor exited 130 with one matching canceled event", result["exitCode"] == 130
                   and len([item for item in result["rawEvents"] if item["event"] == "transcription.canceled" and item.get("taskId") == task_id]) == 1
                   and not any(item["event"] in {"transcription.complete", "transcription.error"} for item in result["rawEvents"]), exitCode=result["exitCode"])
        self.check("recorded workers stopped before helper cleanup", pre_cleanup is not None and pre_cleanup["allRecordedDescendantsStopped"], observation=pre_cleanup)
        self.check("cancellation passed without helper fallback within 30 seconds", not failure and not result.get("helperCleanup", {}).get("attempted", True)
                   and not result.get("trackingErrors") and result["elapsedSeconds"] <= CANCEL_TIMEOUT)
        result["status"] = "passed"
        self.save()

    def complete(self, events: list[dict], name: str) -> dict:
        matches = [item for item in events if item["event"] == name]
        self.check(f"one {name} event", len(matches) == 1)
        return matches[0]

    def compare_text(self, actual: str) -> None:
        self.report["actualText"] = actual
        self.report["referenceComparison"] = {"referenceText": self.reference, "actualText": actual,
                                               "normalizedExactMatch": normalized(actual) == normalized(self.reference),
                                               "normalization": "NFKC, alphanumeric characters and case folding; diagnostic only",
                                               "accuracyScore": None, "claim": "Single scripted English process smoke; not real accuracy"}
        self.check("nonempty text produced", bool(actual.strip()))

    def stream_input(self, duration: float) -> Path:
        ffmpeg = shutil.which("ffmpeg")
        self.check("ffmpeg is already installed", ffmpeg is not None)
        pcm = self.output / "sample-16k-mono.s16"
        self.command("decode short sample for protocol input", [ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-threads", "1",
                     "-filter_threads", "1", "-filter_complex_threads", "1", "-i", str(SAMPLE), "-map", "0:a:0", "-vn", "-sn", "-dn",
                     "-ac", "1", "-ar", "16000", "-t", f"{duration:.9f}", "-c:a", "pcm_s16le", "-threads", "1", "-f", "s16le", str(pcm)], timeout=15)
        raw = pcm.read_bytes()
        self.check("decoded PCM is a bounded nonempty short sample", 0 < len(raw) <= 20 * 16000 * 2 and len(raw) % 2 == 0)
        commands = self.output / "realtime.stdin.jsonl"
        count = 0
        with commands.open("x", encoding="utf-8") as stream:
            for offset in range(0, len(raw), 3200):
                stream.write(json.dumps({"command": "audio.append", "sampleRate": 16000,
                                         "pcm16": base64.b64encode(raw[offset:offset + 3200]).decode("ascii")}, separators=(",", ":")) + "\n")
                count += 1
            stream.write('{"command":"realtime.stop"}\n')
        self.report["streamInput"] = {"pcmPath": str(pcm), "pcmSHA256": sha256(pcm), "pcmBytes": len(raw),
                                      "audioSeconds": len(raw) / 32000, "stdinPath": str(commands), "stdinSHA256": sha256(commands),
                                      "audioAppendCount": count, "chunkSeconds": 0.1, "stopCommandCount": 1,
                                      "feeding": "Ordered unpaced 100ms JSONL chunks through stdin, followed by stop; no microphone or real-time latency claim"}
        self.save()
        return commands

    def run(self) -> int:
        exit_code = 0
        try:
            self.check("project Python runtime is executable", PYTHON.is_file() and os.access(PYTHON, os.X_OK))
            if self.download:
                events = self.run_model(["model.download", self.model_id])
                result = self.complete(events, "model.download.result")
                self.report["downloadResult"] = result
                self.check("download result identifies available pinned model without loading", result.get("modelId") == self.model_id
                           and result.get("revision") == self.model["revision"] and result.get("downloadState") == "available"
                           and result.get("modelLoaded") is False)
            else:
                duration = self.sample()
                self.check("required local model files are present; no implicit download", all(item["present"] for item in self.report["modelFilesBefore"]["requiredFiles"]))
                if self.args.stage == "cancel-low-memory":
                    self.cancel_model()
                elif self.args.stage.startswith("file-"):
                    events = self.run_model(["transcription.start", str(SAMPLE), "--model-id", self.model_id, "--language", "English", "--chunk-seconds", "20"])
                    result = self.complete(events, "transcription.complete")
                    self.check("file completion identifies loaded model", result.get("modelId") == self.model_id and result.get("modelLoaded") is True)
                    self.report["completion"] = result
                    self.compare_text(str(result.get("text", "")))
                elif self.args.stage == "align":
                    events = self.run_model(["alignment.start", str(SAMPLE), "--model-id", self.model_id, "--language", "English", "--text", self.reference])
                    result = self.complete(events, "alignment.complete")
                    words = [item for item in events if item["event"] == "alignment.word"]
                    self.report["completion"], self.report["alignedWords"] = result, words
                    self.check("alignment identifies selected loaded model", result.get("modelId") == self.model_id and result.get("modelLoaded") is True)
                    self.check("alignment reports bounded ordered words", len(words) > 0 and result.get("wordCount") == len(words)
                               and all(math.isfinite(item["startSeconds"]) and math.isfinite(item["endSeconds"])
                                       and 0 <= item["startSeconds"] <= item["endSeconds"] <= duration + 0.03 for item in words)
                               and all(a["startSeconds"] <= b["startSeconds"] for a, b in zip(words, words[1:])), wordCount=len(words))
                    self.compare_text(" ".join(str(item.get("text", "")) for item in words))
                else:
                    stdin = self.stream_input(duration)
                    events = self.run_model(["realtime.start", "--model-id", self.model_id, "--language", "English", "--chunk-seconds", "2", "--max-context-seconds", "20"], stdin_path=stdin)
                    started = self.complete(events, "realtime.started")
                    result = self.complete(events, "realtime.complete")
                    segments = [item for item in events if item["event"] == "realtime.segment"]
                    self.report["completion"], self.report["streamSegments"] = result, segments
                    self.check("stream start and completion identify one model session", started.get("modelId") == result.get("modelId") == self.model_id and started.get("sessionId") == result.get("sessionId"))
                    self.check("stop drains all supplied PCM and final text", abs(result["audioSeconds"] - self.report["streamInput"]["audioSeconds"]) < 1 / 16000
                               and result.get("segmentCount") == len(segments) and events[-1]["event"] == "realtime.complete", audioSeconds=result.get("audioSeconds"))
                    self.compare_text(str(result.get("text", "")))
            self.report["status"] = "passed"
        except KeyboardInterrupt:
            self.report.update({"status": "interrupted", "error": "Interrupted; downloaded files and all completed evidence remain available."})
            exit_code = 130
        except Exception as exc:
            self.report.update({"status": "failed", "error": f"{type(exc).__name__}: {exc}"})
            exit_code = 1
        finally:
            self.report["modelFilesAfter"] = self.model_files()
            self.report["finishedAt"] = now()
            self.report["evidenceFiles"] = [{"path": str(path), "bytes": path.stat().st_size, "sha256": sha256(path)}
                                            for directory in (self.evidence, self.output) for path in directory.iterdir() if path.is_file()]
            self.save()
            print(json.dumps({"status": self.report["status"], "stage": self.args.stage, "report": str(self.args.report),
                              "actualText": self.report.get("actualText"), "maximumResidentSetSizeBytes": self.report.get("maximumResidentSetSizeBytes")}, ensure_ascii=False))
        return exit_code


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stage", choices=STAGES, required=True)
    parser.add_argument("--download-timeout", type=int, default=900, help="Hard timeout between 600 and 900 seconds; inference always has a 180-second limit.")
    parser.add_argument("--report", type=Path)
    args = parser.parse_args()
    if not 600 <= args.download_timeout <= 900:
        parser.error("--download-timeout must be between 600 and 900 seconds")
    args.run_id = datetime.datetime.now(datetime.timezone(datetime.timedelta(hours=8))).strftime("%Y%m%d-%H%M%S-%f") + "-" + uuid.uuid4().hex[:8]
    args.report = (args.report or ROOT / "data/results" / f"model-acceptance-{args.run_id}-{args.stage}.json").absolute()
    starting = {"schemaVersion": 1, "kind": "model-process-smoke", "runID": args.run_id, "stage": args.stage, "status": "starting", "startedAt": now()}
    try:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        with args.report.open("x", encoding="utf-8") as stream:
            stream.write(json.dumps(starting, ensure_ascii=False, indent=2) + "\n")
    except Exception as exc:
        print(json.dumps({"status": "failed", "error": f"Report was not reserved; previous evidence unchanged: {exc}"}, ensure_ascii=False))
        return 2
    previous = signal.getsignal(signal.SIGTERM)

    def interrupt(_signal: int, _frame: object) -> None:
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, interrupt)
    try:
        lock = ROOT / "outputs/acceptance-20261023/model-acceptance.lock"
        lock.parent.mkdir(parents=True, exist_ok=True)
        with lock.open("a") as stream:
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return Acceptance(args).run()
    except Exception as exc:
        try:
            failed = json.loads(args.report.read_text())
        except (OSError, ValueError):
            failed = starting
        failed.update({"status": "failed", "fatalError": f"{type(exc).__name__}: {exc}", "finishedAt": now()})
        atomic_report(args.report, failed)
        print(json.dumps({"status": "failed", "stage": args.stage, "report": str(args.report), "error": str(exc)}, ensure_ascii=False))
        return 1
    finally:
        signal.signal(signal.SIGTERM, previous)


if __name__ == "__main__":
    raise SystemExit(main())
