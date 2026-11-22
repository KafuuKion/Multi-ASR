"""Resumable full-file MP3 transcription with JSONL run records."""

from __future__ import annotations

import argparse
from collections import Counter
from collections.abc import Callable, Iterator
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from contextlib import contextmanager
from dataclasses import dataclass
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import signal
import stat
import string
import subprocess
import sys
import tempfile
from threading import Event
from typing import Any
import unicodedata
import uuid

from . import EXPECTED_MLX_QWEN3_ASR_VERSION, PROTOCOL_VERSION
from .exporters import ExportError, write_exports
from .model_catalog import DEFAULT_CATALOG_PATH
from .output_transactions import publish_file

STATE_NAME = ".multi-asr-batch"
DEFAULT_MODEL = "qwen3-asr-0.6b-fp16"
DEFAULT_CHUNK_SECONDS = 120.0
MAX_JOBS = 4
RECEIPT_VERSION = 1
FORMATS = ("txt", "txt_timed", "json", "srt", "vtt")
Emit = Callable[[dict[str, Any]], None]


class BatchError(ValueError):
    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code


class BatchCanceled(Exception):
    pass


@dataclass(frozen=True)
class Job:
    source: Path
    output: Path
    relative_source: str
    relative_output: str

    def event_fields(self) -> dict[str, str]:
        return {
            "inputPath": str(self.source),
            "outputPath": str(self.output),
            "relativeInputPath": self.relative_source,
            "relativeOutputPath": self.relative_output,
        }


def add_arguments(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--input-dir", required=True, help="Recursively read MP3 files")
    parser.add_argument("--output-dir", required=True, help="Write transcripts and resumable run records here")
    parser.add_argument("--format", default="txt", choices=FORMATS)
    parser.add_argument("--model", "--model-id", dest="model", default=DEFAULT_MODEL, help="Downloaded ASR model ID")
    parser.add_argument("--language", help="Language hint; default is automatic detection")
    parser.add_argument("--chunk-seconds", type=float, default=DEFAULT_CHUNK_SECONDS, help="Maximum audio chunk length, 30–300 seconds; default 120")
    parser.add_argument("--jobs", type=int, default=1, help=f"Simultaneous model workers, 1–{MAX_JOBS}; default 1")
    parser.add_argument(
        "--name-template", default="{parent}/{stem}.{ext}",
        help="Relative output path with {parent}, {stem}, {ext}; {ext} is the output extension without a dot",
    )
    existing = parser.add_mutually_exclusive_group()
    existing.add_argument("--skip-existing", action="store_true", help="Keep existing files even without a matching batch receipt")
    existing.add_argument("--overwrite", action="store_true", help="Replace existing files; verified outputs still skip")
    parser.add_argument("--dry-run", action="store_true", help="List planned input and output paths without loading models or writing files")


def _event(event: str, **fields: Any) -> dict[str, Any]:
    return {"protocolVersion": PROTOCOL_VERSION, "event": event, **fields}


def _cancel_if_requested(stop: Event) -> None:
    if stop.is_set():
        raise BatchCanceled()


@contextmanager
def _cancellation() -> Iterator[Event]:
    stop = Event()

    def request(_signal: int, _frame: object) -> None:
        stop.set()

    handlers = {number: signal.getsignal(number) for number in (signal.SIGINT, signal.SIGTERM)}
    try:
        for number in handlers:
            signal.signal(number, request)
        yield stop
    finally:
        for number, handler in handlers.items():
            signal.signal(number, handler)


def _path_key(path: Path) -> tuple[str, ...]:
    # The regular macOS volume treats case and canonical Unicode aliases as one name.
    return tuple(unicodedata.normalize("NFD", part.casefold()) for part in path.parts)


def _root(value: str) -> Path:
    return Path(value).expanduser().resolve()


def _check_directory(path: Path) -> None:
    try:
        mode = path.lstat().st_mode
    except FileNotFoundError:
        return
    if not stat.S_ISDIR(mode):
        raise BatchError("invalid_output_path", f"Output directory is not a regular directory: {path}")


def _check_target(root: Path, relative: Path) -> None:
    _check_directory(root)
    for parent in reversed(relative.parents):
        _check_directory(root / parent)
    target = root / relative
    try:
        mode = target.lstat().st_mode
    except FileNotFoundError:
        return
    if not stat.S_ISREG(mode):
        raise BatchError("invalid_output_path", f"Output file conflicts with an existing directory, link, or special file: {target}")


def _format_path(template: str, relative: Path, extension: str) -> Path:
    values = {"parent": relative.parent.as_posix(), "stem": relative.stem, "ext": extension}
    rendered = template.format(**values)
    path = Path(rendered)
    if not path.parts or path.is_absolute() or ".." in path.parts or "\0" in rendered or rendered.endswith("/"):
        raise BatchError("invalid_output_path", f"Output name must be a relative file path within the output directory: {rendered!r}")
    if _path_key(path)[0] == STATE_NAME:
        raise BatchError("invalid_output_path", f"Output name uses the reserved batch state directory: {rendered!r}")
    return path


def _raise_walk_error(error: OSError) -> None:
    raise error


def _implementation_digest() -> str:
    sources = Path(__file__).parent
    digest = hashlib.sha256()
    for name in ("batch.py", "__main__.py", "transcription.py", "media_probe.py", "exporters.py"):
        digest.update(hashlib.sha256((sources / name).read_bytes()).digest())
    return digest.hexdigest()


def _plan(args: argparse.Namespace, stop: Event) -> tuple[Path, Path, list[Job], dict[str, Any]]:
    if not 1 <= args.jobs <= MAX_JOBS or not 30 <= args.chunk_seconds <= 300:
        raise BatchError("invalid_arguments", f"--jobs must be between 1 and {MAX_JOBS}, and --chunk-seconds between 30 and 300.")
    for _, field, spec, conversion in string.Formatter().parse(args.name_template):
        if field is not None and (field not in {"stem", "parent", "ext"} or spec or conversion):
            raise BatchError("invalid_name_template", "--name-template only accepts {parent}, {stem}, and {ext}.")
    if not args.name_template or not args.name_template.strip():
        raise BatchError("invalid_name_template", "--name-template must contain an output file name.")

    source_root, output_root = _root(args.input_dir), _root(args.output_dir)
    if not source_root.is_dir():
        raise BatchError("invalid_input_dir", f"Input directory does not exist: {source_root}")
    for parent in (*reversed(output_root.parents), output_root):
        _check_directory(parent)

    catalog = json.loads(DEFAULT_CATALOG_PATH.read_text(encoding="utf-8"))
    model = next((item for item in catalog["models"] if item["id"] == args.model and item["kind"] == "asr"), None)
    if model is None:
        raise BatchError("invalid_model", f"Unknown ASR model ID: {args.model}")
    options = {
        "format": args.format, "modelId": args.model, "modelRevision": model["revision"],
        "language": args.language, "chunkSeconds": args.chunk_seconds,
        "mlxQwen3AsrVersion": EXPECTED_MLX_QWEN3_ASR_VERSION,
        "implementationSHA256": _implementation_digest(),
    }

    extension = "txt" if args.format == "txt_timed" else args.format
    source_root_key = _path_key(source_root)
    output_root_key = _path_key(output_root)
    state_key = _path_key(output_root / STATE_NAME)
    excluded = {state_key}
    if len(output_root_key) > len(source_root_key) and output_root_key[:len(source_root_key)] == source_root_key:
        excluded.add(output_root_key)
    source_keys: set[tuple[str, ...]] = set()
    targets: dict[tuple[str, ...], Path] = {}
    directories: dict[tuple[str, ...], Path] = {}
    jobs = []
    for directory, subdirectories, names in os.walk(source_root, onerror=_raise_walk_error):
        _cancel_if_requested(stop)
        base = Path(directory)
        subdirectories[:] = sorted(
            name for name in subdirectories
            if _path_key(base / name) not in excluded
        )
        for name in sorted(names):
            _cancel_if_requested(stop)
            source = base / name
            if source.suffix.lower() != ".mp3" or not stat.S_ISREG(source.lstat().st_mode):
                continue
            relative_source = source.relative_to(source_root)
            relative_output = _format_path(args.name_template, relative_source, extension)
            output = output_root / relative_output
            key = _path_key(output)
            if key in targets or key in directories:
                conflict = targets.get(key) or directories[key]
                raise BatchError("output_collision", f"Output paths collide: {conflict} and {output}")
            for parent in relative_output.parents:
                parent_key = _path_key(output_root / parent)
                if parent_key in targets:
                    raise BatchError("output_collision", f"Output path is also required as a directory: {targets[parent_key]}")
                directories.setdefault(parent_key, output)
            targets[key] = output
            source_keys.add(_path_key(source))
            jobs.append(Job(source, output, relative_source.as_posix(), relative_output.as_posix()))

    for job in jobs:
        _cancel_if_requested(stop)
        if _path_key(job.output) in source_keys:
            raise BatchError("output_overlaps_input", f"An output would replace an input MP3: {job.output}")
        _check_target(output_root, Path(job.relative_output))
    _check_directory(output_root / STATE_NAME)
    return source_root, output_root, jobs, options


@contextmanager
def _run_lock(state: Path) -> Iterator[None]:
    state.mkdir(mode=0o700, exist_ok=True)
    descriptor = os.open(state / "lock", os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_RDWR, 0o600)
    with os.fdopen(descriptor, "rb") as lock:
        if not stat.S_ISREG(os.fstat(descriptor).st_mode):
            raise BatchError("invalid_output_path", f"Batch lock is not a regular file: {state / 'lock'}")
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise BatchError("batch_locked", f"Another batch is using output directory: {state.parent}") from error
        yield


def _identity(info: os.stat_result) -> tuple[int, int, int, int, int]:
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def _hash_file(path: Path, stop: Event) -> tuple[str, tuple[int, int, int, int, int]]:
    digest = hashlib.sha256()
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, "rb") as handle:
        info = os.fstat(descriptor)
        if not stat.S_ISREG(info.st_mode):
            raise BatchError("invalid_file", f"Expected a regular file: {path}")
        before = _identity(info)
        while block := handle.read(1024 * 1024):
            _cancel_if_requested(stop)
            digest.update(block)
    if before != _identity(path.lstat()):
        raise BatchError("file_changed", f"File changed while it was being read: {path}")
    return digest.hexdigest(), before


def _receipt(
    directory: Path, job: Job, options: dict[str, Any], source_hash: str, output_hash: str,
) -> tuple[Path, bytes]:
    record = {
        "receiptVersion": RECEIPT_VERSION, "inputPath": str(job.source), "inputSHA256": source_hash,
        "relativeOutputPath": job.relative_output, "outputSHA256": output_hash, "options": options,
    }
    payload = (json.dumps(record, sort_keys=True, separators=(",", ":")) + "\n").encode("ascii")
    return directory / (hashlib.sha256(payload).hexdigest() + ".json"), payload


def _verified_receipt(path: Path, payload: bytes) -> bool:
    if not path.is_file() or path.is_symlink():
        return False
    with path.open("rb") as handle:
        return handle.read(len(payload) + 1) == payload


def _save_receipt(target: Path, payload: bytes) -> None:
    with tempfile.TemporaryDirectory(prefix=".receipt-", dir=target.parent) as name:
        staged = Path(name) / "receipt.json"
        with staged.open("wb") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        publish_file(staged, target, overwrite=True)


def _kill_group(pid: int) -> None:
    try:
        os.killpg(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def _worker_command(job: Job, options: dict[str, Any], directory: Path, task: str) -> list[str]:
    chunk = str(options["chunkSeconds"])
    command = [
        sys.executable, "-m", "multi_asr_backend", "_transcription.worker", str(job.source),
        "--model-id", options["modelId"], "--task-id", task, "--working-directory", str(directory),
        "--chunk-seconds", chunk, "--max-chunk-seconds", chunk,
    ]
    if options["language"] is not None:
        command.append("--language=" + options["language"])
    return command


def _worker_status(command: list[str], stdout: Path, stderr: Path, stop: Event) -> int:
    # The public single-file command delegates to this same worker. Owning its
    # group directly also puts the worker's FFmpeg/ffprobe children in our group.
    with stdout.open("wb") as output, stderr.open("wb") as errors:
        _cancel_if_requested(stop)
        worker = subprocess.Popen(
            command, stdin=subprocess.DEVNULL, stdout=output, stderr=errors, start_new_session=True,
        )
        try:
            while True:
                _cancel_if_requested(stop)
                try:
                    return worker.wait(timeout=0.2)
                except subprocess.TimeoutExpired:
                    pass
        finally:
            _kill_group(worker.pid)
            worker.wait()


def _read_transcript(
    stdout: Path, stderr: Path, status: int, task: str, job: Job, stop: Event,
) -> dict[str, Any]:
    started: dict[str, Any] = {}
    complete: dict[str, Any] = {}
    segments: list[dict[str, Any]] = []
    failure: dict[str, Any] = {}
    with stdout.open("rb") as handle:
        for line in handle:
            _cancel_if_requested(stop)
            try:
                item = json.loads(line)
            except (ValueError, UnicodeError):
                continue
            if not isinstance(item, dict) or item.get("protocolVersion") != PROTOCOL_VERSION or item.get("taskId") != task:
                continue
            event = item.get("event")
            if event == "transcription.started":
                started = item
            elif event == "transcription.segment":
                if item.get("segmentIndex") != len(segments):
                    raise BatchError("invalid_worker_output", "Transcription segments are missing or out of order.")
                if item.get("truncated"):
                    raise BatchError("truncated_transcription", "The model did not finish a transcript segment.")
                segments.append(item)
            elif event == "transcription.complete":
                complete = item
            elif event == "transcription.error":
                failure = item.get("error", {})
    if isinstance(failure, dict) and failure:
        raise BatchError(str(failure.get("code", "transcription_failed")), str(failure.get("message", "Transcription failed.")))
    if status or not started or not complete:
        with stderr.open("rb") as handle:
            handle.seek(max(0, stderr.stat().st_size - 4096))
            diagnostic = handle.read(4096).decode("utf-8", errors="replace").strip()
        message = f"Transcription worker exited with status {status} without a complete result."
        raise BatchError("transcription_failed", f"{message} {diagnostic}" if diagnostic else message)
    if complete.get("truncated"):
        raise BatchError("truncated_transcription", "The model did not finish the transcript.")
    start = started.get("startSeconds")
    end = complete.get("decodedAudioSeconds")
    if (
        type(start) not in (int, float) or start != 0
        or type(end) not in (int, float) or not math.isfinite(end) or end <= 0
        or type(complete.get("segmentCount")) is not int or complete["segmentCount"] != len(segments)
        or not isinstance(complete.get("text"), str)
    ):
        raise BatchError("invalid_worker_output", "Transcription has invalid full-file metadata or segment count.")
    for segment in segments:
        segment_start, segment_end = segment.get("startSeconds"), segment.get("endSeconds")
        if (
            type(segment_start) not in (int, float) or type(segment_end) not in (int, float)
            or not 0 <= segment_start <= segment_end <= end + 1e-6
        ):
            raise BatchError("invalid_worker_output", "A transcript segment falls outside the full source timeline.")
    return {
        "sourcePath": str(job.source), "text": complete["text"], "segments": segments, "timeline": "source",
        "selectionStartSeconds": start, "selectionEndSeconds": end,
        "language": complete.get("language"), "audioStreamIndex": complete.get("audioStreamIndex"),
        "modelId": complete.get("modelId"),
    }


def _process_job(
    job: Job, output_root: Path, receipts: Path, options: dict[str, Any], args: argparse.Namespace, stop: Event,
) -> tuple[str, dict[str, Any]]:
    try:
        _cancel_if_requested(stop)
        _check_target(output_root, Path(job.relative_output))
        if job.output.exists() and args.skip_existing:
            return "skipped", {"reason": "explicit_skip_existing"}
        source_hash, source_identity = _hash_file(job.source, stop)
        if job.output.exists():
            output_hash, _ = _hash_file(job.output, stop)
            target, payload = _receipt(receipts, job, options, source_hash, output_hash)
            if _verified_receipt(target, payload):
                return "skipped", {"reason": "verified_receipt", "outputSHA256": output_hash}
            if not args.overwrite:
                raise BatchError("unverified_output", "Existing output has no matching receipt. Use --overwrite or --skip-existing.")
        job.output.parent.mkdir(parents=True, exist_ok=True)
        _check_target(output_root, Path(job.relative_output))
        with tempfile.TemporaryDirectory(prefix=".multi-asr-work-", dir=job.output.parent) as name:
            directory = Path(name)
            stdout, stderr = directory / "worker.jsonl", directory / "worker.stderr"
            task = str(uuid.uuid4())
            status = _worker_status(_worker_command(job, options, directory, task), stdout, stderr, stop)
            result = _read_transcript(stdout, stderr, status, task, job, stop)
            structured, staged = directory / "transcript.json", directory / "result"
            structured.write_text(json.dumps(result, ensure_ascii=True, allow_nan=False), encoding="ascii")
            write_exports(structured, output=staged, export_format=options["format"])
            output_hash, _ = _hash_file(staged, stop)
            if source_identity != _identity(job.source.lstat()):
                raise BatchError("file_changed", f"Input changed during transcription: {job.source}")
            target, payload = _receipt(receipts, job, options, source_hash, output_hash)
            # A receipt alone never marks a file complete. Prewriting it permits
            # verification after an interruption between publication and journaling.
            _save_receipt(target, payload)
            _cancel_if_requested(stop)
            _check_target(output_root, Path(job.relative_output))
            publish_file(staged, job.output, overwrite=args.overwrite)
        return "completed", {"inputSHA256": source_hash, "outputSHA256": output_hash, "segmentCount": len(result["segments"])}
    except BatchCanceled:
        return "canceled", {"reason": "user"}
    except (BatchError, ExportError, OSError, ValueError, OverflowError) as error:
        if stop.is_set():
            return "canceled", {"reason": "user"}
        return "failed", {"error": {"code": getattr(error, "code", "file_failed"), "message": str(error)}}


def _execute(
    jobs: list[Job], output_root: Path, receipts: Path, options: dict[str, Any],
    args: argparse.Namespace, stop: Event, record: Emit,
) -> int:
    pending = iter(jobs)
    counts: Counter[str] = Counter()
    running = {}

    def finish(job: Job, status: str, fields: dict[str, Any]) -> None:
        counts[status] += 1
        record(_event(f"batch.file.{status}", **job.event_fields(), **fields))

    with ThreadPoolExecutor(max_workers=args.jobs) as executor:
        try:
            while True:
                while len(running) < args.jobs and not stop.is_set():
                    job = next(pending, None)
                    if job is None:
                        break
                    record(_event("batch.file.started", **job.event_fields()))
                    future = executor.submit(_process_job, job, output_root, receipts, options, args, stop)
                    running[future] = job
                if not running:
                    break
                done, _ = wait(running, timeout=0.2, return_when=FIRST_COMPLETED)
                for future in done:
                    job = running.pop(future)
                    status, fields = future.result()
                    finish(job, status, fields)
            for job in pending:
                finish(job, "canceled", {"reason": "not_started"})
        except BaseException:
            stop.set()
            raise
    exit_code = 130 if stop.is_set() else (1 if counts["failed"] else 0)
    record(_event("batch.summary", total=len(jobs), exitCode=exit_code, **{
        status: counts[status] for status in ("completed", "skipped", "failed", "canceled")
    }))
    return exit_code


def run(args: argparse.Namespace, *, dry_run: bool, emit: Emit) -> int:
    with _cancellation() as stop:
        try:
            source_root, output_root, jobs, options = _plan(args, stop)
            metadata = {
                "inputDir": str(source_root), "outputDir": str(output_root), "total": len(jobs),
                "jobs": args.jobs, "nameTemplate": args.name_template, "options": options,
                "existing": "skip" if args.skip_existing else "overwrite" if args.overwrite else "verify",
            }
            if dry_run:
                emit(_event("batch.plan", dryRun=True, writes=False, executesModel=False, **metadata))
                for job in jobs:
                    _cancel_if_requested(stop)
                    emit(_event("batch.file.planned", **job.event_fields()))
                return 0
            if not jobs:
                raise BatchError("no_inputs", f"No MP3 files found in {source_root}")
            _cancel_if_requested(stop)
            output_root.mkdir(parents=True, exist_ok=True)
            state = output_root / STATE_NAME
            _check_directory(state)
            with _run_lock(state):
                receipts, runs = state / "receipts", state / "runs"
                for directory in (receipts, runs):
                    _check_directory(directory)
                    directory.mkdir(mode=0o700, exist_ok=True)
                run_id = str(uuid.uuid4())
                manifest = runs / (run_id + ".jsonl")
                with manifest.open("x", encoding="utf-8") as journal:
                    def record(event: dict[str, Any]) -> None:
                        event = {**event, "runId": run_id}
                        journal.write(json.dumps(event, separators=(",", ":"), allow_nan=False) + "\n")
                        journal.flush()
                        emit(event)

                    record(_event("batch.started", **metadata, manifestPath=str(manifest)))
                    return _execute(jobs, output_root, receipts, options, args, stop, record)
        except BatchCanceled:
            emit(_event("batch.summary", exitCode=130, reason="user"))
            return 130
