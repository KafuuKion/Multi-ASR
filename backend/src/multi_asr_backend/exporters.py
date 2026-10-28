"""Deterministic transcript exports from one structured data source."""

from __future__ import annotations

from contextlib import contextmanager
import errno
import json
import math
import os
from pathlib import Path
import shutil
import signal
import tempfile
import threading
from typing import Any

from . import PROTOCOL_VERSION
from .output_transactions import publish_file

EXPORT_FORMATS = ("txt", "txt_timed", "tsv", "json", "srt", "vtt")


def _finite_float(value: str) -> float:
    result = float(value)
    if not math.isfinite(result):
        raise ValueError("Input contains a non-finite number.")
    return result


class ExportError(RuntimeError):
    """An export failure representable on the JSONL protocol."""

    def __init__(self, code: str, message: str, path: Path, *, recovery_path: Path | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.path = path
        self.recovery_path = recovery_path

    def as_event(self) -> dict[str, Any]:
        event = {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "export.error",
            "error": {"code": self.code, "message": self.message, "path": str(self.path)},
        }
        if self.recovery_path is not None:
            event["error"]["recoveryPath"] = str(self.recovery_path)
        return event


class ExportCancelled(KeyboardInterrupt):
    """A requested cancellation after export transaction cleanup."""

    def __init__(self, path: Path) -> None:
        super().__init__("Export was canceled.")
        self.path = path

    def as_event(self) -> dict[str, Any]:
        return {"protocolVersion": PROTOCOL_VERSION, "event": "export.canceled", "path": str(self.path), "reason": "user"}


class _ExportCancellation:
    def __init__(self, path: Path) -> None:
        self.path = path
        self.requested = False

    def request(self, _signum: int, _frame: object) -> None:
        # File creation/rename must finish registering their state before an
        # exception can unwind the transaction. Rollback also stays protected.
        self.requested = True

    def check(self) -> None:
        if self.requested:
            raise ExportCancelled(self.path)


@contextmanager
def _export_cancellation(path: Path):
    cancellation = _ExportCancellation(path)
    previous = {}
    try:
        if threading.current_thread() is threading.main_thread():
            for signum in (signal.SIGTERM, signal.SIGINT):
                previous[signum] = signal.getsignal(signum)
                signal.signal(signum, cancellation.request)
        yield cancellation
    finally:
        for signum, handler in previous.items():
            signal.signal(signum, handler)


def _file_identity(path: Path) -> tuple[int, int]:
    stat = path.lstat()
    return stat.st_dev, stat.st_ino


def publish_export_payloads(payloads: dict[Path, bytes], *, overwrite: bool, failure_path: Path) -> None:
    """Stage a complete export set, restoring prior files on a handled failure.

    Publication is atomic per file, not crash-atomic across several files. The
    persistent staging directory contains a recovery manifest before any old
    destination is moved; rollback failures retain it and all remaining backups.
    """

    with _export_cancellation(failure_path) as cancellation:
        _publish_export_payloads(payloads, overwrite=overwrite, failure_path=failure_path, cancellation=cancellation)


def _publish_export_payloads(payloads: dict[Path, bytes], *, overwrite: bool, failure_path: Path, cancellation: _ExportCancellation) -> None:
    if not payloads:
        return
    parent = next(iter(payloads)).parent
    if any(target.parent != parent for target in payloads):
        raise ExportError("invalid_output_target", "One export set must share a destination directory.", failure_path)
    staging: Path | None = None
    records: list[dict[str, Any]] = []
    multiple = len(payloads) > 1
    try:
        cancellation.check()
        parent.mkdir(parents=True, exist_ok=True)
        for target in payloads:
            if target.is_dir():
                raise ExportError("invalid_output_target", "An export file target is a directory.", target)
            if os.path.lexists(target) and not overwrite:
                raise ExportError("output_exists", "Output file already exists.", target)
        staging = Path(tempfile.mkdtemp(prefix=".multi-asr-export-", dir=parent))
        cancellation.check()
        for index, (target, payload) in enumerate(payloads.items()):
            cancellation.check()
            staged = staging / f"new-{index}"
            descriptor = os.open(staged, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            with os.fdopen(descriptor, "wb") as stream:
                stream.write(payload)
                stream.flush()
                os.fsync(stream.fileno())
            records.append({"target": target, "staged": staged, "backup": staging / f"old-{index}", "identity": _file_identity(staged)})
            cancellation.check()
        if multiple:
            manifest = {"scope": "Handled-failure recovery, not multi-file crash atomicity", "files": [{"target": str(item["target"]), "backup": str(item["backup"]), "staged": str(item["staged"])} for item in records]}
            with (staging / "recovery.json").open("w", encoding="utf-8") as stream:
                json.dump(manifest, stream, ensure_ascii=False, indent=2)
                stream.flush()
                os.fsync(stream.fileno())
            cancellation.check()
            for item in records:
                cancellation.check()
                target = item["target"]
                if os.path.lexists(target):
                    if not overwrite:
                        raise ExportError("output_exists", "Output file already exists.", target)
                    os.replace(target, item["backup"])
                cancellation.check()
        for item in records:
            cancellation.check()
            publish_file(item["staged"], item["target"], overwrite=overwrite)
            if multiple:
                cancellation.check()
        # The last cancellation check commits the complete multi-file set.
        # A single atomic publication commits immediately at its rename/link.
        # Do not interrupt cleanup after backups begin to be discarded.
    except BaseException as error:
        rollback_errors: list[str] = []
        if multiple:
            for item in reversed(records):
                target, backup = item["target"], item["backup"]
                try:
                    exists = os.path.lexists(target)
                    owned = exists and _file_identity(target) == item["identity"]
                    if os.path.lexists(backup):
                        if exists and not owned:
                            raise OSError(f"Target changed during export; preserved it instead of overwriting it: {target}")
                        os.replace(backup, target)
                    elif owned:
                        target.unlink()
                except BaseException as rollback_error:
                    rollback_errors.append(f"{target}: {rollback_error}")
        if rollback_errors:
            # Never let automatic temp cleanup remove the only remaining old copy.
            raise ExportError(
                "output_rollback_failed",
                f"Export failed ({error}); rollback could not restore every file. Backups and recovery.json remain at {staging}. " + "; ".join(rollback_errors),
                failure_path,
                recovery_path=staging,
            ) from error
        if staging is not None:
            try:
                shutil.rmtree(staging)
            except OSError as cleanup_error:
                raise ExportError("output_failed", f"Export failed ({error}); staging cleanup failed: {cleanup_error}", failure_path, recovery_path=staging) from error
        if isinstance(error, ExportError):
            raise
        if isinstance(error, OSError):
            code = "atomic_publication_unsupported" if error.errno in {errno.ENOTSUP, errno.EOPNOTSUPP, errno.ENOSYS} else "output_failed"
            if isinstance(error, FileExistsError):
                code = "output_exists"
            raise ExportError(code, str(error), failure_path) from error
        raise
    if staging is not None:
        try:
            shutil.rmtree(staging)
        except OSError as error:
            raise ExportError("output_cleanup_failed", f"Outputs were published, but staging cleanup failed: {error}", failure_path, recovery_path=staging) from error


def _timestamp(seconds: float, separator: str) -> str:
    total_ms = round(seconds * 1000)
    hours, remainder = divmod(total_ms, 3_600_000)
    minutes, remainder = divmod(remainder, 60_000)
    secs, millis = divmod(remainder, 1000)
    return f"{hours:02d}:{minutes:02d}:{secs:02d}{separator}{millis:03d}"


def _timeline_items(
    raw_items: object,
    *,
    offset: float,
    label: str,
) -> list[dict[str, Any]]:
    if not isinstance(raw_items, list):
        raise ExportError("invalid_input", f"{label} must be a list.", Path(label))

    items: list[dict[str, Any]] = []
    previous_start = -1.0
    for index, raw_item in enumerate(raw_items):
        if not isinstance(raw_item, dict):
            raise ExportError("invalid_input", f"{label}[{index}] must be an object.", Path(label))
        try:
            text = raw_item["text"]
            if not isinstance(text, str) or isinstance(raw_item["startSeconds"], bool) or isinstance(raw_item["endSeconds"], bool):
                raise ValueError("Text must be a string and times must be numeric, not boolean.")
            start = float(raw_item["startSeconds"]) - offset
            end = float(raw_item["endSeconds"]) - offset
        except (KeyError, TypeError, ValueError, OverflowError) as error:
            raise ExportError(
                "invalid_input",
                f"{label}[{index}] has invalid text or time fields.",
                Path(label),
            ) from error
        if not all(math.isfinite(value * 1000) for value in (start, end)):
            raise ExportError("invalid_timeline", f"{label}[{index}] times must be representable as finite milliseconds.", Path(label))
        start, end = round(start, 6), round(end, 6)
        if start < 0 or end < start or start < previous_start:
            raise ExportError(
                "invalid_timeline",
                f"{label}[{index}] is negative, reversed, or out of order.",
                Path(label),
            )
        previous_start = start
        items.append({"text": text, "startSeconds": start, "endSeconds": end})
    return items


def _render_timed_text(segments: list[dict[str, Any]]) -> str:
    return "".join(
        f"[{_timestamp(segment['startSeconds'], '.')} --> "
        f"{_timestamp(segment['endSeconds'], '.')}] {segment['text']}\n"
        for segment in segments
    )


def _render_srt(segments: list[dict[str, Any]]) -> str:
    cues = []
    for index, segment in enumerate(segments, start=1):
        cues.append(
            f"{index}\n"
            f"{_timestamp(segment['startSeconds'], ',')} --> "
            f"{_timestamp(segment['endSeconds'], ',')}\n"
            f"{segment['text']}"
        )
    return "\n\n".join(cues) + ("\n" if cues else "")


def _render_vtt(segments: list[dict[str, Any]]) -> str:
    cues = ["WEBVTT"]
    for segment in segments:
        cues.append(
            f"{_timestamp(segment['startSeconds'], '.')} --> "
            f"{_timestamp(segment['endSeconds'], '.')}\n"
            f"{segment['text']}"
        )
    return "\n\n".join(cues) + "\n"


def _render_tsv(words: list[dict[str, Any]]) -> str:
    rows = ["start\tend\ttext"]
    rows.extend(
        f"{word['startSeconds']:.3f}\t{word['endSeconds']:.3f}\t{word['text']}"
        for word in words
    )
    return "\n".join(rows) + "\n"


def write_exports(
    input_path: str | Path,
    *,
    output: str | Path,
    export_format: str = "txt_timed",
    timeline: str = "source",
    overwrite: bool = False,
) -> dict[str, Any]:
    """Write one or all supported formats from a structured transcript file."""

    source_path = Path(input_path).expanduser().resolve()
    if not source_path.is_file():
        raise ExportError("input_not_found", "Export input file does not exist.", source_path)
    try:
        data = json.loads(
            source_path.read_text(encoding="utf-8"),
            parse_float=_finite_float,
            parse_constant=_finite_float,
        )
    except (OSError, ValueError) as error:
        raise ExportError("invalid_input", str(error), source_path) from error
    if not isinstance(data, dict) or not isinstance(data.get("text"), str):
        raise ExportError("invalid_input", "Input must contain string field 'text'.", source_path)
    if timeline not in {"source", "selection"}:
        raise ExportError("invalid_input", "Timeline must be source or selection.", source_path)

    input_timeline = data.get("timeline")
    if input_timeline not in (None, "source", "selection"):
        raise ExportError("invalid_input", "Input transcript timeline must be source or selection.", source_path)
    if input_timeline == "selection" and data.get("selectionStartSeconds") is None:
        raise ExportError("invalid_input", "Selection-relative input requires an explicit selectionStartSeconds.", source_path)

    try:
        if isinstance(data.get("selectionStartSeconds"), bool):
            raise ValueError("Boolean selection time")
        selection_start = float(data.get("selectionStartSeconds", 0.0))
    except (TypeError, ValueError, OverflowError) as error:
        raise ExportError("invalid_input", "selectionStartSeconds must be numeric.", source_path) from error
    if not math.isfinite(selection_start * 1000) or selection_start < 0:
        raise ExportError("invalid_input", "selectionStartSeconds must be finite, non-negative and representable as milliseconds.", source_path)
    if data.get("selectionEndSeconds") is not None:
        try:
            if isinstance(data["selectionEndSeconds"], bool):
                raise ValueError("Boolean selection time")
            selection_end = float(data["selectionEndSeconds"])
        except (TypeError, ValueError, OverflowError) as error:
            raise ExportError("invalid_input", "selectionEndSeconds must be numeric.", source_path) from error
        if not math.isfinite(selection_end * 1000) or selection_end < selection_start:
            raise ExportError("invalid_input", "selectionEndSeconds must be finite and not before the selection start.", source_path)
    # Export JSON retains source-relative selection metadata even when its
    # paragraph/word times are relative to that selection.
    offset = (selection_start if timeline == "selection" else 0.0) - (selection_start if input_timeline == "selection" else 0.0)
    segments = _timeline_items(data.get("segments"), offset=offset, label="segments")
    raw_words = data.get("words")
    words = _timeline_items(raw_words, offset=offset, label="words") if raw_words is not None else []
    has_words = bool(words)

    if export_format == "all":
        formats = EXPORT_FORMATS if has_words else tuple(
            item for item in EXPORT_FORMATS if item != "tsv"
        )
    else:
        formats = (export_format,)
    if any(item not in EXPORT_FORMATS for item in formats):
        raise ExportError("invalid_input", "Unsupported export format.", source_path)
    if export_format == "tsv" and not has_words:
        raise ExportError("missing_words", "TSV export requires real word timestamps.", source_path)

    transformed = dict(data)
    transformed["timeline"] = timeline
    transformed["segments"] = segments
    if raw_words is not None:
        transformed["words"] = words

    output_path = Path(output).expanduser().resolve()
    if export_format == "all":
        if output_path.exists() and not output_path.is_dir():
            raise ExportError(
                "invalid_output_target",
                "All-format output must be a folder.",
                output_path,
            )
        if output_path.exists() and not overwrite:
            raise ExportError("output_exists", "Output folder already exists.", output_path)
        targets = {
            item: output_path / (
                f"{source_path.stem}.timestamps.txt" if item == "txt_timed" else f"{source_path.stem}.{item}"
            )
            for item in formats
        }
    else:
        if output_path.exists() and output_path.is_dir():
            raise ExportError(
                "invalid_output_target",
                "Single-format output must be a file.",
                output_path,
            )
        if output_path.exists() and not overwrite:
            raise ExportError("output_exists", "Output file already exists.", output_path)
        targets = {export_format: output_path}

    renderers = {
        "txt": lambda: data["text"].rstrip() + "\n",
        "txt_timed": lambda: _render_timed_text(segments),
        "tsv": lambda: _render_tsv(words),
        "json": lambda: json.dumps(transformed, ensure_ascii=False, indent=2) + "\n",
        "srt": lambda: _render_srt(segments),
        "vtt": lambda: _render_vtt(segments),
    }
    rendered = {item: renderers[item]() for item in formats}
    publish_export_payloads({target: rendered[item].encode("utf-8") for item, target in targets.items()}, overwrite=overwrite, failure_path=output_path)

    return {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "export.result",
        "timeline": timeline,
        "files": [{"format": item, "path": str(targets[item])} for item in formats],
    }
