"""Word-level forced alignment in a process separate from ASR."""

from __future__ import annotations

import tempfile
import time
import uuid
from collections.abc import Callable
from pathlib import Path
from typing import Any

from . import PROTOCOL_VERSION
from .media_probe import MediaProbeError, build_file_probe_result, resolve_audio_stream
from .model_catalog import build_model_list_result
from .runtime_metrics import attach_runtime_resources
from .transcription import TranscriptionError, _extract_selection, _validate_range

EventWriter = Callable[[dict[str, Any]], None]
AlignmentRunner = Callable[[str, str, str, str], list[Any]]


class AlignmentError(RuntimeError):
    """An alignment failure representable on the JSONL protocol."""

    def __init__(self, code: str, message: str, path: Path) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.path = path

    def as_event(self, task_id: str | None = None) -> dict[str, Any]:
        event: dict[str, Any] = {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "alignment.error",
            "error": {"code": self.code, "message": self.message, "path": str(self.path)},
        }
        if task_id is not None:
            event["taskId"] = task_id
        return event


def _default_alignment_runner(
    audio_path: str,
    text: str,
    language: str,
    model_path: str,
) -> list[Any]:
    from mlx_qwen3_asr import ForcedAligner
    from mlx_qwen3_asr.audio import load_audio_np

    audio = load_audio_np(audio_path)
    return ForcedAligner(model_path=model_path).align(audio, text, language)


def _resolve_aligner_model(model_id: str) -> dict[str, Any]:
    models = build_model_list_result()["models"]
    model = next((item for item in models if item["id"] == model_id), None)
    if model is None or model["kind"] != "aligner":
        raise AlignmentError(
            "model_not_found",
            "Aligner model ID is not present in the versioned catalog.",
            Path(model_id),
        )
    if model["downloadState"] != "available":
        raise AlignmentError(
            "model_unavailable",
            "Aligner model is not fully downloaded.",
            Path(model["localPath"]),
        )
    return model


def run_alignment(
    input_path: str | Path,
    *,
    text: str,
    language: str,
    model_id: str = "qwen3-forced-aligner-0.6b-fp16",
    start_seconds: float = 0.0,
    end_seconds: float | None = None,
    audio_stream_index: int | None = None,
    task_id: str | None = None,
    emit: EventWriter,
    alignment_runner: AlignmentRunner = _default_alignment_runner,
) -> dict[str, Any]:
    """Align confirmed text to a selected media range and emit word events."""

    path = Path(input_path).expanduser().resolve()
    task_id = task_id or str(uuid.uuid4())
    if not path.is_file():
        raise AlignmentError("file_not_found", "Input file does not exist.", path)
    if not text.strip():
        raise AlignmentError("invalid_text", "Alignment text must not be empty.", path)

    try:
        probe = build_file_probe_result(path)
        audio_stream = resolve_audio_stream(probe, path, audio_stream_index)
    except MediaProbeError as error:
        raise AlignmentError(error.code, error.message, error.path) from error
    selected_audio_stream_index = audio_stream["index"]
    duration = probe["file"]["durationSeconds"]
    if duration is None:
        raise AlignmentError("invalid_range", "Media duration is unavailable.", path)
    try:
        effective_end = _validate_range(start_seconds, end_seconds, duration)
    except ValueError as error:
        raise AlignmentError("invalid_range", str(error), path) from error

    model = _resolve_aligner_model(model_id)
    emit(
        {
            "protocolVersion": PROTOCOL_VERSION,
            "event": "alignment.started",
            "taskId": task_id,
            "sourcePath": str(path),
            "audioStreamIndex": selected_audio_stream_index,
            "modelId": model_id,
            "startSeconds": start_seconds,
            "endSeconds": effective_end,
            "language": language,
            "text": text,
        }
    )

    started_at = time.monotonic()
    try:
        with tempfile.TemporaryDirectory(prefix="multi-asr-align-") as directory:
            selection_path = Path(directory) / "selection.wav"
            _extract_selection(path, selection_path, start_seconds, effective_end, selected_audio_stream_index)
            words = alignment_runner(
                str(selection_path),
                text,
                language,
                model["localPath"],
            )
    except TranscriptionError as error:
        raise AlignmentError(error.code, error.message, error.path) from error
    except Exception as error:
        raise AlignmentError("alignment_failed", str(error), path) from error

    for index, word in enumerate(words):
        emit(
            {
                "protocolVersion": PROTOCOL_VERSION,
                "event": "alignment.word",
                "taskId": task_id,
                "wordIndex": index,
                "text": word.text,
                "startSeconds": start_seconds + float(word.start_time),
                "endSeconds": start_seconds + float(word.end_time),
            }
        )

    complete = {
        "protocolVersion": PROTOCOL_VERSION,
        "event": "alignment.complete",
        "taskId": task_id,
        "modelId": model_id,
        "audioStreamIndex": selected_audio_stream_index,
        "wordCount": len(words),
        "elapsedSeconds": time.monotonic() - started_at,
        "modelLoaded": True,
    }
    attach_runtime_resources(complete)
    emit(complete)
    return complete
