"""Deterministic transcript exports from one structured data source."""

from __future__ import annotations

import json
import math
from pathlib import Path
from typing import Any

from . import PROTOCOL_VERSION

EXPORT_FORMATS = ("txt", "txt_timed", "tsv", "json", "srt", "vtt")


def _finite_float(value: str) -> float:
    result = float(value)
    if not math.isfinite(result):
        raise ValueError("Input contains a non-finite number.")
    return result


class ExportError(RuntimeError):
    """An export failure representable on the JSONL protocol."""

    def __init__(self, code: str, message: str, path: Path) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.path = path

    def as_event(self) -> dict[str, Any]:
        return {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "export.error",
            "error": {"code": self.code, "message": self.message, "path": str(self.path)},
        }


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
            text = str(raw_item["text"])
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

    try:
        selection_start = float(data.get("selectionStartSeconds", 0.0))
    except (TypeError, ValueError, OverflowError) as error:
        raise ExportError("invalid_input", "selectionStartSeconds must be numeric.", source_path) from error
    if not math.isfinite(selection_start) or selection_start < 0:
        raise ExportError("invalid_input", "selectionStartSeconds must be finite and non-negative.", source_path)
    if data.get("selectionEndSeconds") is not None:
        try:
            selection_end = float(data["selectionEndSeconds"])
        except (TypeError, ValueError, OverflowError) as error:
            raise ExportError("invalid_input", "selectionEndSeconds must be numeric.", source_path) from error
        if not math.isfinite(selection_end) or selection_end < selection_start:
            raise ExportError("invalid_input", "selectionEndSeconds must be finite and not before the selection start.", source_path)
    offset = selection_start if timeline == "selection" else 0.0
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
        output_path.mkdir(parents=True, exist_ok=True)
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
        output_path.parent.mkdir(parents=True, exist_ok=True)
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
    try:
        for item, target in targets.items():
            target.write_text(rendered[item], encoding="utf-8")
    except OSError as error:
        raise ExportError("output_failed", str(error), output_path) from error

    return {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "export.result",
        "timeline": timeline,
        "files": [{"format": item, "path": str(targets[item])} for item in formats],
    }
